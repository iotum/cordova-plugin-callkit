#import "CordovaCall.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <PushKit/PushKit.h>
#import <CallKit/CallKit.h>
#import <AVFoundation/AVFoundation.h>
#import "WebSocketAdvanced.h"
#import <SocketRocket/SocketRocket.h>
#import <WebRTC/RTCAudioSession.h>
#import <WebRTC/RTCAudioSessionConfiguration.h>

static const NSUInteger MAX_PENDING_LOG_MESSAGES = 500;
// After a cellular call interrupts a held call, CallKit can fulfill the unhold without ever calling
// didActivateAudioSession; activate the session ourselves if it has not done so by then.
static const NSTimeInterval UNHOLD_AUDIO_ACTIVATION_TIMEOUT = 1.0;
// Activation fails while another app still holds the audio (e.g. Phone releasing it slowly), so retry.
static const NSTimeInterval UNHOLD_AUDIO_ACTIVATION_RETRY_DELAYS[] = {1.0, 2.0, 4.0};
static const NSUInteger UNHOLD_AUDIO_ACTIVATION_RETRY_COUNT = sizeof(UNHOLD_AUDIO_ACTIVATION_RETRY_DELAYS) / sizeof(UNHOLD_AUDIO_ACTIVATION_RETRY_DELAYS[0]);

@interface CordovaCallCoordinator : NSObject <CordovaCallCommands, PKPushRegistryDelegate, CXProviderDelegate, CXCallObserverDelegate, RTCAudioSessionDelegate>
@property (nonatomic, weak) CordovaCall *bridge;
@property (nonatomic, readonly) id<CDVCommandDelegate> commandDelegate;
@property (nonatomic, strong) PKPushRegistry *voipRegistry;
@property (nonatomic, strong) CXProvider *provider;
@property (nonatomic, strong) CXCallController *callController;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *activeCalls;
@property (nonatomic, strong) NSMutableSet<NSString *> *endedSessionIds;
@property (nonatomic, strong) NSMutableSet<NSUUID *> *otherAppCallUUIDs;
@property (nonatomic, copy) NSString *VoIPPushCallbackId;
@property (nonatomic, copy) NSString *VoIPPushToken;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *pendingPushNotifications;
@property (nonatomic, copy) NSString *logCallbackId;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingLogMessages;
@property (nonatomic) NSUInteger droppedLogMessageCount;
@property (nonatomic, strong) NSMutableSet<NSUUID *> *dummyCallUUIDs;
+ (instancetype)sharedCoordinator;
- (void)resetBridgeCallbacks;
- (void)closeBridgeSockets;
- (void)logMessage:(NSString *)message;
- (void)sendLogMessage:(NSString *)line;
@end

@implementation CordovaCallCoordinator

BOOL hasVideo = NO;
NSString* appName;
NSString* ringtone;
NSString* icon;
BOOL includeInRecents = NO;
NSMutableDictionary<NSString*, NSMutableArray*> *callbackIds;
NSDictionary* pendingCallFromRecents;
BOOL monitorAudioRouteChange = NO;
// YES between CallKit's didActivateAudioSession and didDeactivateAudioSession
BOOL callKitAudioSessionActive = NO;
// YES while the active audio session was activated by the unhold fallback rather than by CallKit
BOOL manualAudioSessionActivation = NO;
BOOL enableDTMF = YES;

NSString* callBackUrl;
NSTimer *keepAlive;
BOOL keepAliveInBackground = NO;
double keepAliveInterval = 0.2;
NSMutableDictionary* webSockets;
UIBackgroundTaskIdentifier bgTask;

NSMutableArray* pendingCallResponses;
NSString* const PENDING_RESPONSE_ANSWER = @"pendingResponseAnswer";
NSString* const PENDING_RESPONSE_REJECT = @"pendingResponseReject";
// answerCall rejection message when the call ended (callEnded: true in the result)
NSString* const ANSWER_ERROR_CALL_ENDED = @"call ended";

// Saved audio session state captured before setupAudioSession; restored in teardownAudioSession.
AVAudioSessionCategory _savedAudioCategory;
AVAudioSessionMode _savedAudioMode;
AVAudioSessionCategoryOptions _savedAudioCategoryOptions = 0;
BOOL _audioSessionStateSaved = NO;

NSString* const KEY_VOIP_PUSH_TOKEN = @"PK_deviceToken";

+ (instancetype)sharedCoordinator
{
    NSAssert([NSThread isMainThread], @"CallKit must start on the main thread");
    static CordovaCallCoordinator *coordinator;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        coordinator = [CordovaCallCoordinator new];
        [coordinator start];
    });
    return coordinator;
}

- (id<CDVCommandDelegate>)commandDelegate
{
    return self.bridge.commandDelegate;
}

- (void)start
{
    bgTask = UIBackgroundTaskInvalid;
    CXProviderConfiguration *providerConfiguration;
    NSBundle *bundle = [NSBundle mainBundle];
    appName = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?:
              [bundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"Call";
    providerConfiguration = [[CXProviderConfiguration alloc] initWithLocalizedName:appName];
    providerConfiguration.maximumCallGroups = 3; // Max calls allowed to be handled at once as a group, including held calls
    providerConfiguration.maximumCallsPerCallGroup = 5; // Max simultaneous active calls allowed
    NSMutableSet *handleTypes = [[NSMutableSet alloc] init];
    [handleTypes addObject:@(CXHandleTypePhoneNumber)];
    providerConfiguration.supportedHandleTypes = handleTypes;
    providerConfiguration.supportsVideo = NO;
    if (@available(iOS 11.0, *)) {
        providerConfiguration.includesCallsInRecents = NO;
    }
    dispatch_queue_t mainQueue = dispatch_get_main_queue();
    self.provider = [[CXProvider alloc] initWithConfiguration:providerConfiguration];
    [self.provider setDelegate:self queue:mainQueue];
    self.callController = [[CXCallController alloc] initWithQueue:mainQueue];
    self.activeCalls = [[NSMutableDictionary alloc] init];
    self.endedSessionIds = [[NSMutableSet alloc] init];
    self.dummyCallUUIDs = [[NSMutableSet alloc] init];
    // No calls of ours exist yet, so every live call is from another app.
    self.otherAppCallUUIDs = [[NSMutableSet alloc] init];
    for (CXCall *call in self.callController.callObserver.calls) {
        if (!call.hasEnded) [self.otherAppCallUUIDs addObject:call.UUID];
    }
    [self.callController.callObserver setDelegate:self queue:nil];
    [[RTCAudioSession sharedInstance] addDelegate:self];
    //initialize callback dictionary
    callbackIds = [[NSMutableDictionary alloc]initWithCapacity:5];
    [callbackIds setObject:[NSMutableArray array] forKey:@"answer"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"reject"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"hangup"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"sendCall"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"receiveCall"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"mute"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"unmute"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"speakerOn"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"speakerOff"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"DTMF"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"hold"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"unhold"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"audioRouteChange"];
    [callbackIds setObject:[NSMutableArray array] forKey:@"group"];

    // Add call response (answer or reject) to pending if event listeners are not added at the time of responding
    pendingCallResponses = [NSMutableArray new];

    //allows user to make call from recents
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(receiveCallFromRecents:) name:@"RecentsCallNotification" object:nil];
    //detect Audio Route Changes to make speakerOn and speakerOff event handlers
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAudioRouteChange:) name:AVAudioSessionRouteChangeNotification object:nil];

    // Add a listener to keep the JS alive when it is in the background
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_keepAliveInBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stopKeepAliveInterval) name:UIApplicationWillEnterForegroundNotification object:nil];

    self.VoIPPushToken = [[NSUserDefaults standardUserDefaults] stringForKey:KEY_VOIP_PUSH_TOKEN];
    self.pendingPushNotifications = [NSMutableDictionary new];
    webSockets = [[NSMutableDictionary alloc] init];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleRemotePushNotification:) name:@"CallkitHandleRemotePushNotification" object:nil];

    // Enable delivery only after CallKit and all native call state are ready.
    self.voipRegistry = [[PKPushRegistry alloc] initWithQueue:mainQueue];
    self.voipRegistry.delegate = self;
    self.voipRegistry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
    [self logMessage:@"Native CallKit and PushKit initialized"];
}

// CallKit - Interface
- (void)updateProviderConfig
{
    CXProviderConfiguration *providerConfiguration;
    providerConfiguration = [[CXProviderConfiguration alloc] initWithLocalizedName:appName];
    providerConfiguration.maximumCallGroups = 3; // Max simultaneous active calls allowed
    providerConfiguration.maximumCallsPerCallGroup = 5; // Max calls allowed to be handled at once as a group, including held calls
    if(ringtone != nil) {
        providerConfiguration.ringtoneSound = ringtone;
    }
    if(icon != nil) {
        UIImage *iconImage = [UIImage imageNamed:icon];
        NSData *iconData = UIImagePNGRepresentation(iconImage);
        providerConfiguration.iconTemplateImageData = iconData;
    }
    NSMutableSet *handleTypes = [[NSMutableSet alloc] init];
    [handleTypes addObject:@(CXHandleTypePhoneNumber)];
    providerConfiguration.supportedHandleTypes = handleTypes;
    providerConfiguration.supportsVideo = NO;
    if (@available(iOS 11.0, *)) {
        providerConfiguration.includesCallsInRecents = includeInRecents;
    }

    self.provider.configuration = providerConfiguration;
}

- (void)setupAudioSession
{
    @try {
        AVAudioSession *sessionInstance = [AVAudioSession sharedInstance];

        // Capture the host app's audio session state the first time we configure it for a call,
        // so teardownAudioSession can restore exactly what was there before.
        @synchronized(self) {
            if (!_audioSessionStateSaved) {
                _savedAudioCategory = sessionInstance.category;
                _savedAudioMode = sessionInstance.mode;
                _savedAudioCategoryOptions = sessionInstance.categoryOptions;
                _audioSessionStateSaved = YES;
            }
        }

        NSError *categoryError = nil;
        BOOL categoryConfigured = [sessionInstance setCategory:AVAudioSessionCategoryPlayAndRecord
                                                   withOptions: AVAudioSessionCategoryOptionAllowBluetooth
                                                              | AVAudioSessionCategoryOptionAllowAirPlay
                                                              | AVAudioSessionCategoryOptionAllowBluetoothA2DP
                                                         error:&categoryError];
        if (!categoryConfigured) {
            [self logMessage:[NSString stringWithFormat:@"Failed to set audio session category: %@", categoryError]];
        }

        NSError *modeError = nil;
        // AVAudioSessionModeVoiceChat enables iOS hardware AEC (via the Voice Processing I/O audio unit).
        // WebRTC software AEC/AGC/NS is disabled via audioSourceWithConstraints in PluginGetUserMedia
        // to prevent double-processing on top of the iOS hardware AEC.
        AVAudioSessionMode targetMode = hasVideo ? AVAudioSessionModeVideoChat : AVAudioSessionModeVoiceChat;
        BOOL modeConfigured = [sessionInstance setMode:targetMode error:&modeError];
        if (!modeConfigured) {
            [self logMessage:[NSString stringWithFormat:@"Failed to set audio session mode: %@", modeError]];
        }
        [self logMessage:[NSString stringWithFormat:@"setupAudioSession: mode set to %@", targetMode]];

        // Override the WebRTC audio session configuration so that when the native WebRTC layer
        // configures the audio session at peer connection time (around connectCall), it uses
        // our desired mode. cedeAudioSessionToCallKit=true stops iosrtc's own code from touching
        // the session, but RTCAudioSessionConfiguration.webRTCConfiguration is still applied by
        // libwebrtc internally — so we override it here to keep the mode consistent.
        RTCAudioSessionConfiguration *webRTCConfig = [RTCAudioSessionConfiguration webRTCConfiguration];
        webRTCConfig.category = AVAudioSessionCategoryPlayAndRecord;
        webRTCConfig.categoryOptions = AVAudioSessionCategoryOptionAllowBluetooth
                                     | AVAudioSessionCategoryOptionAllowAirPlay
                                     | AVAudioSessionCategoryOptionAllowBluetoothA2DP;
        webRTCConfig.mode = targetMode;  // AVAudioSessionMode is NSString* in ObjC, no .rawValue needed
        [RTCAudioSessionConfiguration setWebRTCConfiguration:webRTCConfig];
        [self logMessage:[NSString stringWithFormat:@"setupAudioSession: RTCAudioSessionConfiguration updated to mode=%@", targetMode]];
    }
    @catch (NSException *exception) {
        [self logMessage:@"Unknown error returned from setupAudioSession"];
    }
}

- (void)teardownAudioSession
{
    @try {
        AVAudioSession *sessionInstance = [AVAudioSession sharedInstance];

        // Restore whatever category/options/mode the host app had before the call began.
        AVAudioSessionCategory categoryToRestore = _audioSessionStateSaved ? _savedAudioCategory : AVAudioSessionCategoryPlayback;
        AVAudioSessionCategoryOptions optionsToRestore = _audioSessionStateSaved ? _savedAudioCategoryOptions : AVAudioSessionCategoryOptionMixWithOthers;
        AVAudioSessionMode modeToRestore = _audioSessionStateSaved ? _savedAudioMode : AVAudioSessionModeDefault;

        NSError *categoryError = nil;
        BOOL categoryConfigured = [sessionInstance setCategory:categoryToRestore
                                                   withOptions:optionsToRestore
                                                         error:&categoryError];
        if (!categoryConfigured) {
            [self logMessage:[NSString stringWithFormat:@"Failed to reset audio session category: %@", categoryError]];
        }

        NSError *modeError = nil;
        BOOL modeConfigured = [sessionInstance setMode:modeToRestore error:&modeError];
        if (!modeConfigured) {
            [self logMessage:[NSString stringWithFormat:@"Failed to reset audio session mode: %@", modeError]];
        }
        [self logMessage:[NSString stringWithFormat:@"teardownAudioSession: audio session restored to %@/%@ (options: %lu)", categoryToRestore, modeToRestore, (unsigned long)optionsToRestore]];

        // Clear the saved state so the next call captures a fresh snapshot.
        _audioSessionStateSaved = NO;
        _savedAudioCategory = nil;
        _savedAudioMode = nil;
        _savedAudioCategoryOptions = 0;
    }
    @catch (NSException *exception) {
        [self logMessage:@"Unknown error returned from teardownAudioSession"];
    }
}

- (void)setupAudioSession:(CDVInvokedUrlCommand*)command
{
    [self setupAudioSession];
    CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Audio session setup complete"];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setAppName:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    NSString* proposedAppName = [command.arguments objectAtIndex:0];

    if (proposedAppName != nil && [proposedAppName length] > 0) {
        appName = proposedAppName;
        [self updateProviderConfig];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"App Name Changed Successfully"];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"App Name Can't Be Empty"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setIcon:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    NSString* proposedIconName = [command.arguments objectAtIndex:0];

    if (proposedIconName == nil || [proposedIconName length] == 0) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"Icon Name Can't Be Empty"];
    } else if([UIImage imageNamed:proposedIconName] == nil) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"This icon does not exist. Make sure to add it to your project the right way."];
    } else {
        icon = proposedIconName;
        [self updateProviderConfig];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Icon Changed Successfully"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setRingtone:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    NSString* proposedRingtoneName = [command.arguments objectAtIndex:0];

    if (proposedRingtoneName == nil || [proposedRingtoneName length] == 0) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"Ringtone Name Can't Be Empty"];
    } else {
        ringtone = [NSString stringWithFormat: @"%@.caf", proposedRingtoneName];
        [self updateProviderConfig];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Ringtone Changed Successfully"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setIncludeInRecents:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    includeInRecents = [[command.arguments objectAtIndex:0] boolValue];
    [self updateProviderConfig];
    pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"includeInRecents Changed Successfully"];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setDTMFState:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    enableDTMF = [[command.arguments objectAtIndex:0] boolValue];
    pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"enableDTMF Changed Successfully"];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setAllowUnmute:(CDVInvokedUrlCommand*)command
{
    NSString *sessionId = [command.arguments objectAtIndex:0];
    BOOL value = [[command.arguments objectAtIndex:1] boolValue];
    CDVPluginResult *pluginResult = nil;
    if (self.activeCalls[sessionId]) {
        self.activeCalls[sessionId][@"allowUnmute"] = @(value);
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"allowUnmute Changed Successfully"];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"No active call for sessionId"];
    }
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)setVideo:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    hasVideo = [[command.arguments objectAtIndex:0] boolValue];
    [self updateProviderConfig];
    pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"hasVideo Changed Successfully"];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

// TODO: Resolve JS promise after processPendingActivateEmitsSkippingTypes like sendCall
// Ensures WebRTC is initialized before allowing any mute/unmute actions
- (void)receiveCall:(CDVInvokedUrlCommand*)command
{
    BOOL hasId = ![[command.arguments objectAtIndex:1] isEqual:[NSNull null]];
    NSString* callName = [command.arguments objectAtIndex:0];
    if (![callName isKindOfClass:[NSString class]] || [callName length] == 0) {
        callName = nil;
    }
    NSString* callId = hasId?[command.arguments objectAtIndex:1]:callName;
    if (callId == nil) {
        callId = @"Unknown";
    }
    NSString* sessionId = [command.arguments objectAtIndex:2];
    // We must always be provided a sessionId because we need to identify the call
    if (sessionId == nil) {
        [self logMessage:@"receiveCall: cannot report an incoming call without a sessionId"];
        [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"sessionId cannot be nil"] callbackId:command.callbackId];
        return;
    }

    // If this was called from JS, we'll need to create a new activeCall entry
    NSMutableDictionary *call = self.activeCalls[sessionId];
    [self.endedSessionIds removeObject:sessionId]; // an explicit new report supersedes an earlier ended call
    if (!call) {
        self.activeCalls[sessionId] = [self newActiveCallEntryWithUUID:[[NSUUID alloc] init]];
    }

    [self _reportIncomingCallForSessionId:sessionId callName:callName callId:callId completion:^(NSError * _Nullable error, BOOL dismissed) {
        if (error != nil) {
            [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:[error localizedDescription]] callbackId:command.callbackId];
        } else if (dismissed) {
            [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Incoming call dismissed before answer"] callbackId:command.callbackId];
        } else {
            [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Incoming call successful"] callbackId:command.callbackId];
        }
    }];
}

// Reports the activeCalls entry for sessionId to CallKit as a new incoming call. Once registered, a dismiss or an
// answer requested while the report was in flight is applied. Emits the receiveCall event.
- (void)_reportIncomingCallForSessionId:(NSString *)sessionId
                               callName:(NSString *)callName
                                 callId:(NSString *)callId
                             completion:(void (^)(NSError * _Nullable error, BOOL dismissed))completion
{
    NSMutableDictionary *entry = self.activeCalls[sessionId];
    if ([entry[@"reportInFlight"] boolValue]) {
        [self logMessage:[NSString stringWithFormat:@"incoming report: joining in-flight report; sessionId=%@ callUUID=%@", sessionId, entry[@"callUUID"]]];
        [entry[@"reportCompletions"] addObject:[completion copy]];
        return;
    }
    NSMutableArray *reportCompletions = [NSMutableArray arrayWithObject:[completion copy]];
    entry[@"reportCompletions"] = reportCompletions;
    void (^completeReport)(NSError *, BOOL) = ^(NSError *error, BOOL dismissed) {
        NSArray *completions = [reportCompletions copy];
        [reportCompletions removeAllObjects];
        for (void (^reportCompletion)(NSError *, BOOL) in completions) {
            reportCompletion(error, dismissed);
        }
    };
    NSUUID *callUUID = entry[@"callUUID"];
    entry[@"reportInFlight"] = @YES;

    CXHandle *handle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:callId];
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = handle;
    callUpdate.hasVideo = NO;
    callUpdate.localizedCallerName = callName;
    callUpdate.supportsGrouping = YES;
    callUpdate.supportsUngrouping = NO;
    callUpdate.supportsHolding = YES;
    callUpdate.supportsDTMF = enableDTMF;
    [self logMessage:[NSString stringWithFormat:@"incoming report: reporting to CallKit; sessionId=%@ callUUID=%@", sessionId, callUUID]];
    [self.provider reportNewIncomingCallWithUUID:callUUID update:callUpdate completion:^(NSError * _Nullable error) {
        if (self.activeCalls[sessionId] != entry) {
            [self logMessage:[NSString stringWithFormat:@"incoming report: completion belongs to a removed or replaced call; sessionId=%@ callUUID=%@ error=%@", sessionId, callUUID, error]];
            completeReport(error, NO);
            return;
        }
        entry[@"reportInFlight"] = @NO;
        if (error != nil) {
            [self logMessage:[NSString stringWithFormat:@"incoming report: CallKit rejected report; sessionId=%@ callUUID=%@ error=%@", sessionId, callUUID, error]];
            if (![entry[@"reportSucceeded"] boolValue]) {
                entry[@"pendingAnswer"] = @NO;
                [self _settleAnswerWaitersForSessionId:sessionId errorMessage:[error localizedDescription]];
                [self.pendingPushNotifications removeObjectForKey:sessionId];
                [self.activeCalls removeObjectForKey:sessionId];
            }
            completeReport(error, NO);
            return;
        }
        self.activeCalls[sessionId][@"reportSucceeded"] = @YES;
        [self logMessage:[NSString stringWithFormat:@"incoming report: CallKit accepted report; sessionId=%@ callUUID=%@", sessionId, callUUID]];
        if ([entry[@"pendingEndAfterReport"] boolValue]) {
            [self logMessage:[NSString stringWithFormat:@"incoming report: applying end requested before registration; sessionId=%@ callUUID=%@", sessionId, callUUID]];
            [self.provider reportCallWithUUID:callUUID endedAtDate:nil reason:CXCallEndedReasonRemoteEnded];
            [self rejectPendingCommandsForSessionId:sessionId];
            [self _removeEndedCallForSessionId:sessionId];
            completeReport(nil, YES);
            return;
        }
        // If a dismiss arrived while reportNewIncomingCallWithUUID was in-flight,
        // end the call immediately now that CallKit has registered it.
        // This prevents the dismiss being silently dropped during cold launch.
        if ([self.activeCalls[sessionId][@"pendingDismiss"] boolValue]) {
            [self logMessage:[NSString stringWithFormat:@"reportIncomingCall completion: pendingDismiss set, ending call for sessionId: %@", sessionId]];
            completeReport(nil, YES);
            [self _dismissRingingCall:sessionId];
            return;
        }
        completeReport(nil, NO);
        if (self.activeCalls[sessionId] == entry && [entry[@"pendingAnswer"] boolValue]) {
            [self logMessage:[NSString stringWithFormat:@"reportIncomingCall completion: pendingAnswer set, answering call for sessionId: %@", sessionId]];
            [self _requestAnswerCallActionForSessionId:sessionId];
        }
    }];
    for (id callbackId in callbackIds[@"receiveCall"]) {
        CDVPluginResult* pluginResult = nil;
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"receiveCall event called successfully"];
        [pluginResult setKeepCallbackAsBool:YES];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
    }
}

// Answers an incoming call through CallKit, as if the user answered it in the CallKit UI, so CallKit activates the
// audio session. Reports the call to CallKit first if it does not know it (e.g. its ringing push was not sent).
// Resolves once didActivateAudioSession has handled the answer: create the call's media only after that.
// It must not wait for WebRTC's audioSessionDidStartPlayOrRecord, which needs a peer connection to exist.
// Arguments: sessionId, callName, callId (handle), callData (payload of the answer/reject events).
- (void)answerCall:(CDVInvokedUrlCommand*)command
{
    id sessionIdArg = [command argumentAtIndex:0];
    if (![sessionIdArg isKindOfClass:[NSString class]] || [sessionIdArg length] == 0) {
        [self logMessage:@"answerCall: rejected because sessionId is missing or invalid"];
        [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"sessionId cannot be empty"] callbackId:command.callbackId];
        return;
    }
    NSString *sessionId = sessionIdArg;
    id callNameArg = [command argumentAtIndex:1];
    NSString *callName = ([callNameArg isKindOfClass:[NSString class]] && [callNameArg length] > 0) ? callNameArg : nil;
    id callIdArg = [command argumentAtIndex:2];
    NSString *callId = ([callIdArg isKindOfClass:[NSString class]] && [callIdArg length] > 0) ? callIdArg : (callName ?: @"Unknown");
    id callDataArg = [command argumentAtIndex:3];
    NSString *callData = ([callDataArg isKindOfClass:[NSString class]] && [callDataArg length] > 0) ? callDataArg : nil;

    NSMutableDictionary *entry = self.activeCalls[sessionId];
    CXCall *call = [self callForSessionId:sessionId];
    [self logMessage:[NSString stringWithFormat:@"answerCall: app requested answer; sessionId=%@ callUUID=%@", sessionId, entry[@"callUUID"]]];
    if (call.hasEnded || [entry[@"pendingDismiss"] boolValue] || [entry[@"pendingEnd"] boolValue] ||
        (!entry && !call && [self.endedSessionIds containsObject:sessionId])) {
        [self logMessage:[NSString stringWithFormat:@"answerCall: rejected because call is ending or ended; sessionId=%@ observerEnded=%d pendingDismiss=%d pendingEnd=%d endedSession=%d",
            sessionId, call.hasEnded, [entry[@"pendingDismiss"] boolValue], [entry[@"pendingEnd"] boolValue], [self.endedSessionIds containsObject:sessionId]]];
        NSDictionary *resultDict = @{ @"message": ANSWER_ERROR_CALL_ENDED, @"sessionId": sessionId, @"callEnded": @YES };
        [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict] callbackId:command.callbackId];
        return;
    }
    if (call.isOutgoing || [entry[@"isOutgoing"] boolValue]) {
        [self logMessage:[NSString stringWithFormat:@"answerCall: rejected because this is an outgoing call; sessionId=%@", sessionId]];
        NSDictionary *resultDict = @{ @"message": @"Not an incoming call", @"sessionId": sessionId };
        [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict] callbackId:command.callbackId];
        return;
    }

    BOOL needsReport = NO;
    if (!call && ![entry[@"reportInFlight"] boolValue] && ![entry[@"reportSucceeded"] boolValue]) {
        // Unknown to CallKit, or a stale entry: report it as a new call
        if (entry) {
            [self rejectPendingCommandsForSessionId:sessionId];
        }
        NSString *previousCallData = entry[@"callData"];
        entry = [self newActiveCallEntryWithUUID:[[NSUUID alloc] init]];
        if (previousCallData) {
            entry[@"callData"] = previousCallData;
        }
        self.activeCalls[sessionId] = entry;
        needsReport = YES;
    }
    if (callData && !entry[@"callData"]) {
        entry[@"callData"] = callData;
    }
    [entry[@"answerWaiters"] addObject:command.callbackId];

    if (call || [entry[@"reportSucceeded"] boolValue]) {
        if (call.hasConnected) {
            // Already answered (e.g. in the CallKit UI): settle once its audio activation was handled
            BOOL waitingForAudio = [self _hasPendingAnswerEmitForSessionId:sessionId];
            [self logMessage:[NSString stringWithFormat:@"answerCall: already connected; %@; sessionId=%@",
                waitingForAudio ? @"waiting for audio activation" : @"no answer activation pending", sessionId]];
            if (!waitingForAudio) {
                [self _settleAnswerWaitersForSessionId:sessionId errorMessage:nil];
            }
        } else {
            [self _requestAnswerCallActionForSessionId:sessionId];
        }
        return;
    }

    // Answer once the in-flight (or the following) report has registered the call with CallKit
    entry[@"pendingAnswer"] = @YES;
    [self logMessage:[NSString stringWithFormat:@"answerCall: %@ before answering; sessionId=%@ callUUID=%@",
        needsReport ? @"reporting an unregistered incoming call" : @"waiting for the in-flight incoming report", sessionId, entry[@"callUUID"]]];
    if (needsReport) {
        [self _reportIncomingCallForSessionId:sessionId callName:callName callId:callId completion:^(NSError * _Nullable error, BOOL dismissed) {}];
    }
}

- (void)_requestAnswerCallActionForSessionId:(NSString *)sessionId
{
    NSMutableDictionary *entry = self.activeCalls[sessionId];
    entry[@"pendingAnswer"] = @NO;
    CXCall *call = [self callForSessionId:sessionId];
    if (!entry || call.hasEnded || [entry[@"pendingDismiss"] boolValue] || [entry[@"pendingEnd"] boolValue] ||
        (!call && ![entry[@"reportSucceeded"] boolValue])) {
        [self logMessage:[NSString stringWithFormat:@"answerCall: cannot submit answer because call is ending, ended, or not registered; sessionId=%@", sessionId]];
        [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
        return;
    }
    if ([entry[@"answerActivationCompleted"] boolValue] || call.hasConnected) {
        BOOL waitingForAudio = [self _hasPendingAnswerEmitForSessionId:sessionId];
        [self logMessage:[NSString stringWithFormat:@"answerCall: no second answer action needed; %@; sessionId=%@",
            waitingForAudio ? @"waiting for audio activation" : @"no answer activation pending", sessionId]];
        if (!waitingForAudio) {
            [self _settleAnswerWaitersForSessionId:sessionId errorMessage:nil];
        }
        return;
    }
    if ([entry[@"answerRequested"] boolValue] || [self _hasPendingAnswerEmitForSessionId:sessionId]) {
        [self logMessage:[NSString stringWithFormat:@"answerCall: joining existing %@; sessionId=%@",
            [entry[@"answerRequested"] boolValue] ? @"answer transaction" : @"answer awaiting audio activation", sessionId]];
        return;
    }
    entry[@"answerRequested"] = @YES;

    CXAnswerCallAction *answerAction = [[CXAnswerCallAction alloc] initWithCallUUID:entry[@"callUUID"]];
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:answerAction];
    // Mark the action as programmatic (no callbackId: answerWaiters are settled instead), so its deferred answer
    // is not emitted as a CallKit UI answer event. Pre-populated as performAnswerCallAction can fire first.
    entry[@"callbackMap"][answerAction.UUID.UUIDString] = [@{ @"event": @"answerCall" } mutableCopy];
    [self logMessage:[NSString stringWithFormat:@"answerCall: submitting transaction; sessionId=%@ callUUID=%@ actionUUID=%@", sessionId, answerAction.callUUID, answerAction.UUID]];
    [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
        if (error == nil) {
            [self logMessage:[NSString stringWithFormat:@"answerCall: CallKit accepted transaction; sessionId=%@ actionUUID=%@", sessionId, answerAction.UUID]];
            return;
        }
        [self logMessage:[NSString stringWithFormat:@"answerCall: CallKit rejected transaction; sessionId=%@ actionUUID=%@ error=%@", sessionId, answerAction.UUID, error]];
        if (self.activeCalls[sessionId] != entry) {
            [self logMessage:[NSString stringWithFormat:@"answerCall: ignoring transaction failure for removed or replaced call; sessionId=%@ actionUUID=%@", sessionId, answerAction.UUID]];
            return;
        }
        [entry[@"callbackMap"] removeObjectForKey:answerAction.UUID.UUIDString];
        entry[@"answerRequested"] = @NO;
        CXCall *currentCall = [self callForSessionId:sessionId];
        if (currentCall.hasEnded || [entry[@"pendingDismiss"] boolValue] || [entry[@"pendingEnd"] boolValue]) {
            [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
            return;
        }
        if (currentCall.hasConnected || [entry[@"answerActivationCompleted"] boolValue] ||
            [self _hasPendingAnswerEmitForSessionId:sessionId]) {
            // Answered meanwhile (e.g. in the CallKit UI): settle once its audio activation was handled
            BOOL waitingForAudio = [self _hasPendingAnswerEmitForSessionId:sessionId];
            [self logMessage:[NSString stringWithFormat:@"answerCall: answer already in progress or completed despite transaction failure; %@; sessionId=%@",
                waitingForAudio ? @"waiting for audio activation" : @"no answer activation pending", sessionId]];
            if (!waitingForAudio) {
                [self _settleAnswerWaitersForSessionId:sessionId errorMessage:nil];
            }
            return;
        }
        [self _settleAnswerWaitersForSessionId:sessionId errorMessage:[error localizedDescription]];
    }];
}

- (BOOL)_hasPendingAnswerEmitForSessionId:(NSString *)sessionId
{
    NSArray *pendingEmits = self.activeCalls[sessionId][@"pendingActivateAudioSessionEmits"];
    return [[pendingEmits valueForKey:@"type"] containsObject:@"answer"];
}

// Settles the answerCall promises of a session: resolved without errorMessage, rejected with it.
- (void)_settleAnswerWaitersForSessionId:(NSString *)sessionId errorMessage:(nullable NSString *)errorMessage
{
    NSMutableArray *waiters = self.activeCalls[sessionId][@"answerWaiters"];
    if (waiters.count == 0) {
        return;
    }
    NSArray *callbackIdsToSettle = [waiters copy];
    [waiters removeAllObjects];
    [self logMessage:[NSString stringWithFormat:@"%@ answerCall promise(s) for sessionId: %@%@", errorMessage ? @"rejected" : @"resolved", sessionId, errorMessage ? [NSString stringWithFormat:@" (%@)", errorMessage] : @""]];
    NSDictionary *resultDict = @{
        @"message": errorMessage ?: @"answerCall event called successfully",
        @"sessionId": sessionId,
        @"callEnded": @([errorMessage isEqualToString:ANSWER_ERROR_CALL_ENDED])
    };
    for (NSString *callbackId in callbackIdsToSettle) {
        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:(errorMessage ? CDVCommandStatus_ERROR : CDVCommandStatus_OK) messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
    }
}

- (void)sendCall:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"sendCall"];
    NSString* callName = [command.arguments objectAtIndex:0];
    if (![callName isKindOfClass:[NSString class]] || [callName length] == 0) {
        callName = nil;
    }
    BOOL hasId = ![[command.arguments objectAtIndex:1] isEqual:[NSNull null]];
    NSString* callId = hasId ? [command.arguments objectAtIndex:1] : callName;
    if (![callId isKindOfClass:[NSString class]] || [callId length] == 0) {
        callId = @"Unknown";
    }
    NSString* sessionId = [command.arguments objectAtIndex:2];
    NSUUID *callUUID = [[NSUUID alloc] init];
    [self.endedSessionIds removeObject:sessionId];
    self.activeCalls[sessionId] = [self newActiveCallEntryWithUUID:callUUID];
    self.activeCalls[sessionId][@"isOutgoing"] = @YES;

    CXHandle *handle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:callId];
    CXStartCallAction *startCallAction = [[CXStartCallAction alloc] initWithCallUUID:callUUID handle:handle];
    startCallAction.contactIdentifier = callName;
    startCallAction.video = NO;
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:startCallAction];
    // Pre-populate callbackMap before requestTransaction: performStartCallAction can fire
    // before the requestTransaction completion block.
    self.activeCalls[sessionId][@"callbackMap"][startCallAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"sendCall" } mutableCopy];
    [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
        if (error != nil) {
            // Transaction was rejected before reaching performStartCallAction — clean up.
            [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:startCallAction.UUID.UUIDString];
            [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:[error localizedDescription]] callbackId:command.callbackId];
        }
    }];
}

- (void)connectCall:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"connectCall"];
    CDVPluginResult* pluginResult = nil;
    NSString* sessionId = [command.arguments objectAtIndex:0];
    NSString* recentsSessionId = ([command.arguments count] > 1 && ![[command.arguments objectAtIndex:1] isEqual:[NSNull null]])
                                  ? [command.arguments objectAtIndex:1] : nil;

    // If recentsSessionId provided, remap the activeCalls entry to the real sessionId
    if (recentsSessionId && self.activeCalls[recentsSessionId]) {
        self.activeCalls[sessionId] = self.activeCalls[recentsSessionId];
        [self.activeCalls removeObjectForKey:recentsSessionId];
    }

    CXCall *call = [self callForSessionId:sessionId];

    if(call && !call.hasConnected) {
        [self.provider reportOutgoingCallWithUUID:call.UUID connectedAtDate:nil];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Call connected successfully"];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"No call exists for you to connect"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)updateCallName:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"updateCallName"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    id callNameArg = [command.arguments objectAtIndex:1];
    NSString* callName = ([callNameArg isKindOfClass:[NSString class]] && [callNameArg length] > 0) ? callNameArg : nil;
    CDVPluginResult* pluginResult = nil;

    if (!callName) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"No callName provided, nothing to update"];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
        return;
    }

    CXCall *call = [self callForSessionId:sessionId];
    if (call) {
        CXCallUpdate *update = [[CXCallUpdate alloc] init];
        update.localizedCallerName = callName;
        [self.provider reportCallWithUUID:call.UUID updated:update];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Call name updated successfully"];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"No call exists for the given sessionId"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)endCall:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"endCall"];
    [self stopKeepAlive:nil];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    CXCall *call = [self callForSessionId:sessionId];
    NSMutableDictionary *entry = self.activeCalls[sessionId];
    if (entry) {
        if ([entry[@"pendingAnswer"] boolValue] || [entry[@"answerRequested"] boolValue] ||
            [self _hasPendingAnswerEmitForSessionId:sessionId]) {
            [self logMessage:[NSString stringWithFormat:@"endCall: app requested end while answer was pending; sessionId=%@", sessionId]];
        }
        entry[@"pendingEnd"] = @YES;
        entry[@"pendingAnswer"] = @NO;
        [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
    } else if (!call && [sessionId isKindOfClass:[NSString class]] && sessionId.length > 0) {
        [self.endedSessionIds addObject:sessionId];
    }
    BOOL answerActivated = [entry[@"answerActivationCompleted"] boolValue];
    if ([entry[@"reportInFlight"] boolValue] && ![entry[@"reportSucceeded"] boolValue] &&
        !call.hasConnected && !answerActivated) {
        [self logMessage:[NSString stringWithFormat:@"endCall: deferring end until CallKit registers the incoming call; sessionId=%@", sessionId]];
        entry[@"pendingEndAfterReport"] = @YES;
        [self.endedSessionIds addObject:sessionId];
        NSDictionary *resultDict = @{ @"message": @"Call end deferred until registration", @"sessionId": sessionId };
        [self.commandDelegate sendPluginResult:[CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict] callbackId:command.callbackId];
        return;
    }
    NSUUID *callUUID = call.UUID ?: (([entry[@"reportSucceeded"] boolValue] || answerActivated) ? entry[@"callUUID"] : nil);

    if(callUUID) {
        CXEndCallAction *endCallAction = [[CXEndCallAction alloc] initWithCallUUID:callUUID];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:endCallAction];
        // Pre-populate callbackMap before requestTransaction: performEndCallAction can fire
        // before the requestTransaction completion block.
        self.activeCalls[sessionId][@"callbackMap"][endCallAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"endCall" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                // Transaction was rejected before reaching performEndCallAction — clean up.
                if (self.activeCalls[sessionId] == entry) {
                    [entry[@"callbackMap"] removeObjectForKey:endCallAction.UUID.UUIDString];
                    BOOL hasPendingEndCommand = [[[entry[@"callbackMap"] allValues] valueForKey:@"event"] containsObject:@"endCall"];
                    BOOL hasPendingHangup = [[entry[@"pendingDeactivateAudioSessionEmits"] valueForKey:@"type"] containsObject:@"hangup"];
                    entry[@"pendingEnd"] = @(hasPendingEndCommand || hasPendingHangup || [entry[@"pendingEndAfterReport"] boolValue]);
                }
                [self logMessage:[error localizedDescription]];
                NSDictionary *resultDict = @{ @"message": [error localizedDescription], @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        NSDictionary *resultDict = @{ @"message": @"No call exists to end", @"sessionId": sessionId };
        CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

- (void)registerEvent:(CDVInvokedUrlCommand*)command
{
    NSString* eventName = [command.arguments objectAtIndex:0];
    if(callbackIds[eventName] != nil) {
        [callbackIds[eventName] addObject:command.callbackId];
    }
    if(pendingCallFromRecents && [eventName isEqual:@"sendCall"]) {
        NSDictionary *callData = pendingCallFromRecents;
        CDVPluginResult* pluginResult = nil;
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:callData];
        [pluginResult setKeepCallbackAsBool:YES];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }

    // In case of registerEvent answer or reject called after responding to call, trigger cordova event for the appropriate answer
    if ([eventName isEqualToString:@"answer"]) {
        // Gets all of the pending answer call responses, actions on each one and then deletes them all from pendingCallResponses
        NSArray *answers = [pendingCallResponses filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"type == %@", PENDING_RESPONSE_ANSWER]];
        for (NSDictionary *answer in answers) {
            [self logMessage:[NSString stringWithFormat:@"registerEvent: replaying queued CallKit UI answer; sessionId=%@", answer[@"sessionId"]]];
            [self sendCordovaEventForCallResponse:@"answer" callData:answer[@"callData"]];
        }
        [pendingCallResponses removeObjectsInArray:answers];
    }
    if ([eventName isEqualToString:@"reject"]) {
        // Gets all of the pending reject call responses, actions on each one and then deletes them all from pendingCallResponses
        NSArray *rejects = [pendingCallResponses filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"type == %@", PENDING_RESPONSE_REJECT]];
        for (NSDictionary *reject in rejects) {
            [self logMessage:[NSString stringWithFormat:@"registerEvent: replaying queued reject; sessionId=%@", reject[@"sessionId"]]];
            [self sendCordovaEventForCallResponse:@"reject" callData:reject[@"callData"]];
        }
        [pendingCallResponses removeObjectsInArray:rejects];
    }
}

- (void)mute:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"facetalk initiated mute"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    CXCall *call = [self callForSessionId:sessionId];
    if (call) {
        CXSetMutedCallAction *muteAction = [[CXSetMutedCallAction alloc] initWithCallUUID:call.UUID muted:YES];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:muteAction];
        [self logMessage:[NSString stringWithFormat:@"Programmatically Muting Call: sessionId=%@, actionUUID=%@", sessionId, muteAction.UUID.UUIDString]];
        // Pre-populate callbackMap before requestTransaction: performSetMutedCallAction fires
        // before the requestTransaction completion block, so the entry must already be present.
        self.activeCalls[sessionId][@"callbackMap"][muteAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"mute" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                // Transaction was rejected before reaching performSetMutedCallAction — clean up.
                [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:muteAction.UUID.UUIDString];
                [self logMessage:[NSString stringWithFormat:@"Error occurred muting Call: sessionId=%@, actionUUID=%@, error=%@", sessionId, muteAction.UUID.UUIDString, error.localizedDescription]];
                NSDictionary *resultDict = @{ @"message": @"An error occurred", @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        NSDictionary *resultDict = @{ @"message": @"No active call to mute", @"sessionId": sessionId };
        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

- (void)unmute:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"facetalk initiated unmute"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    CXCall *call = [self callForSessionId:sessionId];
    if (call) {
        CXSetMutedCallAction *unmuteAction = [[CXSetMutedCallAction alloc] initWithCallUUID:call.UUID muted:NO];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:unmuteAction];
        [self logMessage:[NSString stringWithFormat:@"Programmatically Unmuting Call: sessionId=%@, actionUUID=%@", sessionId, unmuteAction.UUID.UUIDString]];
        // Pre-populate callbackMap before requestTransaction: performSetMutedCallAction fires
        // before the requestTransaction completion block, so the entry must already be present.
        self.activeCalls[sessionId][@"callbackMap"][unmuteAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"unmute" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                // Transaction was rejected before reaching performSetMutedCallAction — clean up.
                [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:unmuteAction.UUID.UUIDString];
                [self logMessage:[NSString stringWithFormat:@"Error occurred unmuting Call: sessionId=%@, actionUUID=%@, error=%@", sessionId, unmuteAction.UUID.UUIDString, error.localizedDescription]];
                NSDictionary *resultDict = @{ @"message": @"An error occurred", @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        NSDictionary *resultDict = @{ @"message": @"No active call to unmute", @"sessionId": sessionId };
        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

// Resolves the JS promise for a programmatic command (mute/unmute/hold/unhold/sendCall/endCall).
// Called from performSetMutedCallAction, performSetHeldCallAction, and didActivate/DeactivateAudioSession.
- (void)resolveCommandForSessionId:(NSString *)sessionId actionUUIDString:(NSString *)uuidStr
{
    NSMutableDictionary *entry = self.activeCalls[sessionId][@"callbackMap"][uuidStr];
    if (!entry) return;
    [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:uuidStr];
    NSString *callbackId = entry[@"callbackId"];
    if (!callbackId) return;
    [self logMessage:[NSString stringWithFormat:@"resolved %@ promise for sessionId: %@", entry[@"event"], sessionId]];
    NSDictionary *resultDict = @{ @"message": [NSString stringWithFormat:@"%@ event called successfully", entry[@"event"]], @"sessionId": sessionId };
    CDVPluginResult *result = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
    [self.commandDelegate sendPluginResult:result callbackId:callbackId];
}

// Rejects any pending programmatic-command promises for a session with a "call ended" error.
// Called when a session is torn down so outstanding JS promises always settle.
// Removes the call entry and remembers the session as ended so late answerCall retries are rejected
- (void)_removeEndedCallForSessionId:(NSString *)sessionId
{
    [self.pendingPushNotifications removeObjectForKey:sessionId];
    [self.activeCalls removeObjectForKey:sessionId];
    [self.endedSessionIds addObject:sessionId];
}

- (void)rejectPendingCommandsForSessionId:(NSString *)sessionId
{
    [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
    NSMutableDictionary *callbackMap = self.activeCalls[sessionId][@"callbackMap"];
    for (NSString *uuidStr in [callbackMap allKeys]) {
        NSMutableDictionary *entry = callbackMap[uuidStr];
        if (![entry isKindOfClass:[NSMutableDictionary class]]) continue;
        NSString *cbId = entry[@"callbackId"];
        if (cbId) {
            [self logMessage:[NSString stringWithFormat:@"rejectPendingCommandsForSessionId: rejecting %@ promise for sessionId: %@", entry[@"event"], sessionId]];
            NSDictionary *resultDict = @{ @"message": @"call ended", @"sessionId": sessionId };
            CDVPluginResult *result = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
            [self.commandDelegate sendPluginResult:result callbackId:cbId];
        }
    }
    [self.activeCalls[sessionId] removeObjectForKey:@"callbackMap"];
}

- (void)speakerOn:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    AVAudioSession *sessionInstance = [AVAudioSession sharedInstance];
    [self logMessage:@"Programmatically turning speaker on"];
    BOOL success = [sessionInstance overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:nil];
    if(success) {
      pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Speakerphone is on"];
    } else {
      pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"An error occurred"];
    }
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)speakerOff:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    AVAudioSession *sessionInstance = [AVAudioSession sharedInstance];
    [self logMessage:@"Programmatically turning speaker off"];
    BOOL success = [sessionInstance overrideOutputAudioPort:AVAudioSessionPortOverrideNone error:nil];
    if(success) {
      pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Speakerphone is off"];
    } else {
      pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"An error occurred"];
    }
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)getAudioRoute:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    @try {
        AVAudioSession *sessionInstance = [AVAudioSession sharedInstance];
        AVAudioSessionRouteDescription* currentRoute = [sessionInstance currentRoute];

        NSString* currentOutputType = @"Unknown";
        if([currentRoute.outputs count] > 0) {
            currentOutputType = [currentRoute.outputs[0] portType];
        }

        NSString* standardRoute = [self convertIOSOutputTypeToStandardRoute:currentOutputType];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:standardRoute];
    }
    @catch (NSException *exception) {
        [self logMessage:[NSString stringWithFormat:@"Error getting audio route: %@", exception.reason]];
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"Failed to get current audio route"];
    }
    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

- (void)callNumber:(CDVInvokedUrlCommand*)command
{
    CDVPluginResult* pluginResult = nil;
    NSString* phoneNumber = [command.arguments objectAtIndex:0];
    NSString* telNumber = [@"tel://" stringByAppendingString:phoneNumber];
    if (@available(iOS 10.0, *)) {
      [[UIApplication sharedApplication] openURL:[NSURL URLWithString:telNumber]
                                         options:nil
                                         completionHandler:^(BOOL success) {
                                           if(success) {
                                             CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Call Successful"];
                                             [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
                                           } else {
                                             CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"Call Failed"];
                                             [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
                                           }
                                         }];
    } else {
      BOOL success = [[UIApplication sharedApplication] openURL:[NSURL URLWithString:telNumber]];
      if(success) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"Call Successful"];
      } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsString:@"Call Failed"];
      }
      [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }

}

- (void)receiveCallFromRecents:(NSNotification *) notification
{
    NSString* callID = notification.object[@"callId"];
    NSString* callName = notification.object[@"callName"];
    NSUUID *callUUID = [[NSUUID alloc] init];
    NSString *recentsSessionId = [NSString stringWithFormat:@"recents:%@", callID];
    self.activeCalls[recentsSessionId] = [self newActiveCallEntryWithUUID:callUUID];
    CXHandle *handle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:callID];
    CXStartCallAction *startCallAction = [[CXStartCallAction alloc] initWithCallUUID:callUUID handle:handle];
    startCallAction.video = [notification.object[@"isVideo"] boolValue]?YES:NO;
    startCallAction.contactIdentifier = callName;
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:startCallAction];
    [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
        if (error == nil) {
        } else {
            [self logMessage:[error localizedDescription]];
        }
    }];
}

- (void)handleAudioRouteChange:(NSNotification *) notification
{
    // AVAudioSessionRouteChangeNotification is delivered on an internal AVAudioSession background
    // thread. Dispatch to the main thread so that route-change handling is serialized with UI
    // callbacks (which also run on the main thread).
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleAudioRouteChange:notification];
        });
        return;
    }

    if(monitorAudioRouteChange) {
        NSNumber* reasonValue = notification.userInfo[AVAudioSessionRouteChangeReasonKey];
        int reason = [reasonValue intValue];

        // Filter out truly unimportant route changes
        if (reason == AVAudioSessionRouteChangeReasonUnknown || reason == AVAudioSessionRouteChangeReasonWakeFromSleep) {
            return;
        }

        AVAudioSessionRouteDescription* previousRouteKey = notification.userInfo[AVAudioSessionRouteChangePreviousRouteKey];
        AVAudioSessionRouteDescription* currentRoute = [[AVAudioSession sharedInstance] currentRoute];

        NSString* currentOutputType = ([currentRoute.outputs count] > 0) ? [currentRoute.outputs[0] portType] : @"Unknown";
        NSString* prevOutputType = ([previousRouteKey.outputs count] > 0) ? [previousRouteKey.outputs[0] portType] : @"Unknown";
        NSString* reasonString = [self getRouteChangeReasonString:reason];

        // Always log every route change so we can diagnose reverts even when monitoring is off.
        [self logMessage:[NSString stringWithFormat:@"audioRouteChange: %@ → %@ (reason: %@, monitorActive=%d, category=%@, mode=%@)",
            prevOutputType, currentOutputType, reasonString,
            monitorAudioRouteChange,
            [AVAudioSession sharedInstance].category,
            [AVAudioSession sharedInstance].mode]];

        if([previousRouteKey.outputs count] > 0) {
            AVAudioSessionPortDescription *output = previousRouteKey.outputs[0];

            // Track speaker state based on user-initiated Override events (covers CallKit UI speaker button).
            // Only do this during an active call (monitorAudioRouteChange=YES) so that system-teardown
            // Override notifications after performEndCallAction don't incorrectly re-activate speaker state.
            // Emit legacy speakerOn/speakerOff events unconditionally so JS always learns of
            // route changes regardless of whether monitorAudioRouteChange is set. The monitoring
            // flag only gates speaker-tracking — not event delivery.
            if(![output.portType isEqual:AVAudioSessionPortBuiltInSpeaker] && [currentOutputType isEqual:AVAudioSessionPortBuiltInSpeaker]) {
                for (id callbackId in callbackIds[@"speakerOn"]) {
                    CDVPluginResult* pluginResult = nil;
                    pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"speakerOn event called successfully"];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }
            } else if([output.portType isEqual:AVAudioSessionPortBuiltInSpeaker] && ![currentOutputType isEqual:AVAudioSessionPortBuiltInSpeaker]) {
                for (id callbackId in callbackIds[@"speakerOff"]) {
                    CDVPluginResult* pluginResult = nil;
                    pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:@"speakerOff event called successfully"];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }
            }
        }

        // Always emit audioRouteChange to JS listeners — not gated by monitorAudioRouteChange.
        // performEndCallAction clears the flag immediately (to prevent teardown events from
        // triggering speaker-polling logic), but concurrent or overlapping calls may still be
        // active and JS needs to stay informed about route changes.
        NSDictionary *routeChangeData = @{
            @"reason": reasonValue,
            @"reasonString": reasonString,
            @"currentOutputType": currentOutputType,
            @"route": [self convertIOSOutputTypeToStandardRoute:currentOutputType],
            @"changeType": @"routeChanged"
        };

        [self logMessage:[NSString stringWithFormat:@"Audio route changed to: %@ (reason: %@)", currentOutputType, reasonString]];

        for (id callbackId in callbackIds[@"audioRouteChange"]) {
            CDVPluginResult* pluginResult = nil;
            pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:routeChangeData];
            [pluginResult setKeepCallbackAsBool:YES];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
        }
    }
}

- (NSString*)convertIOSOutputTypeToStandardRoute:(NSString*)iosOutputType
{
    if ([iosOutputType isEqualToString:AVAudioSessionPortBuiltInReceiver]) {
        return @"earpiece";
    } else if ([iosOutputType isEqualToString:AVAudioSessionPortBuiltInSpeaker]) {
        return @"speaker";
    } else if ([iosOutputType isEqualToString:AVAudioSessionPortBluetoothHFP] || 
               [iosOutputType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
               [iosOutputType isEqualToString:AVAudioSessionPortBluetoothLE]) {
        return @"bluetooth";
    } else if ([iosOutputType isEqualToString:AVAudioSessionPortHeadphones] || 
               [iosOutputType isEqualToString:AVAudioSessionPortHeadsetMic]) {
        return @"wired_headset";
    } else {
        return @"unknown";
    }
}

- (NSString*)getRouteChangeReasonString:(int)reason
{
    switch(reason) {
        case AVAudioSessionRouteChangeReasonUnknown: return @"Unknown";
        case AVAudioSessionRouteChangeReasonNewDeviceAvailable: return @"NewDeviceAvailable";
        case AVAudioSessionRouteChangeReasonOldDeviceUnavailable: return @"OldDeviceUnavailable"; 
        case AVAudioSessionRouteChangeReasonCategoryChange: return @"CategoryChange";
        case AVAudioSessionRouteChangeReasonOverride: return @"Override"; // This fires when overrideOutputAudioPort is called
        case AVAudioSessionRouteChangeReasonWakeFromSleep: return @"WakeFromSleep";
        case AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory: return @"NoSuitableRouteForCategory";
        case AVAudioSessionRouteChangeReasonRouteConfigurationChange: return @"RouteConfigurationChange";
        default: return [NSString stringWithFormat:@"Reason%d", reason];
    }
}

- (void)group:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"programmatically grouping calls"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    NSString* groupWithSessionId = [command.arguments objectAtIndex:1];
    CXCall *call = [self callForSessionId:sessionId];
    CXCall *callToGroupWith = [self callForSessionId:groupWithSessionId];
    if (call && callToGroupWith) {
        CXSetGroupCallAction *groupAction = [[CXSetGroupCallAction alloc] initWithCallUUID:call.UUID callUUIDToGroupWith:callToGroupWith.UUID];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:groupAction];
        self.activeCalls[sessionId][@"callbackMap"][groupAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"group" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:groupAction.UUID.UUIDString];
                [self logMessage:[NSString stringWithFormat:@"Error occurred grouping calls: %@", error.localizedDescription]];
                NSDictionary *resultDict = @{ @"message": @"group event error", @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        CDVPluginResult* pluginResult = nil;
        NSDictionary *resultDict = @{ @"message": @"no active calls to group", @"sessionId": sessionId };
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

- (void)hold:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"facetalk initiated hold"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    CXCall *call = [self callForSessionId:sessionId];
    if (call) {
        CXSetHeldCallAction *holdAction = [[CXSetHeldCallAction alloc] initWithCallUUID:call.UUID onHold:YES];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:holdAction];
        [self logMessage:[NSString stringWithFormat:@"Programmatically Holding Call: %@", sessionId]];
        // Pre-populate callbackMap before requestTransaction: performSetHeldCallAction can fire
        // before the requestTransaction completion block.
        self.activeCalls[sessionId][@"callbackMap"][holdAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"hold" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                // Transaction was rejected before reaching performSetHeldCallAction — clean up.
                [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:holdAction.UUID.UUIDString];
                [self logMessage:@"Error occurred holding Call"];
                NSDictionary *resultDict = @{ @"message": @"hold event error", @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        NSDictionary *resultDict = @{ @"message": @"no active call to hold", @"sessionId": sessionId };
        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

- (void)unhold:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"facetalk initiated unhold"];
    NSString* sessionId = [command.arguments objectAtIndex:0];
    CXCall *call = [self callForSessionId:sessionId];
    if (call) {
        CXSetHeldCallAction *unholdAction = [[CXSetHeldCallAction alloc] initWithCallUUID:call.UUID onHold:NO];
        CXTransaction *transaction = [[CXTransaction alloc] initWithAction:unholdAction];
        [self logMessage:[NSString stringWithFormat:@"Programmatically Unholding Call: %@", sessionId]];
        // Pre-populate callbackMap before requestTransaction: performSetHeldCallAction can fire
        // before the requestTransaction completion block.
        self.activeCalls[sessionId][@"callbackMap"][unholdAction.UUID.UUIDString] = [@{ @"callbackId": command.callbackId, @"event": @"unhold" } mutableCopy];
        [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
            if (error != nil) {
                // Transaction was rejected before reaching performSetHeldCallAction — clean up.
                [self.activeCalls[sessionId][@"callbackMap"] removeObjectForKey:unholdAction.UUID.UUIDString];
                [self logMessage:@"Error occurred unholding Call"];
                NSDictionary *resultDict = @{ @"message": @"unhold event error", @"sessionId": sessionId };
                CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR messageAsDictionary:resultDict];
                [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
            }
        }];
    } else {
        NSDictionary *resultDict = @{ @"message": @"no active call to unhold", @"sessionId": sessionId };
        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
    }
}

// CallKit - Provider
- (void)providerDidReset:(CXProvider *)provider
{
    [self logMessage:@"providerDidReset"];
}

- (void)provider:(CXProvider *)provider performStartCallAction:(CXStartCallAction *)action
{
    [self logMessage:@"performStartCallAction"];
    [self setupAudioSession];
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = action.handle;
    callUpdate.hasVideo = NO;
    callUpdate.localizedCallerName = action.contactIdentifier;
    callUpdate.supportsGrouping = YES;
    callUpdate.supportsUngrouping = NO;
    callUpdate.supportsHolding = YES;
    callUpdate.supportsDTMF = enableDTMF;

    [self.provider reportCallWithUUID:action.callUUID updated:callUpdate];
    [action fulfill];
    NSString *recentsSessionId = [NSString stringWithFormat:@"recents:%@", action.handle.value];
    BOOL isRecentsCall = self.activeCalls[recentsSessionId] != nil;
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    if (sessionId) {
        // Store the sendCall payload per session; it will be emitted later from
        // pendingActivateAudioSessionEmits handling.
        self.activeCalls[sessionId][@"pendingStartCallData"] = @{@"callName":action.contactIdentifier ?: action.handle.value ?: @"", @"callId": action.handle.value ?: @"", @"isVideo": action.video?@YES:@NO, @"message": @"sendCall event called successfully", @"recentsSessionId": isRecentsCall ? recentsSessionId : [NSNull null]};
        [self.activeCalls[sessionId][@"pendingActivateAudioSessionEmits"] addObject:@{@"uuid": action.UUID.UUIDString, @"type": @"sendCall"}];
    }
}

- (void)processPendingActivateEmitsSkippingTypes:(NSSet<NSString *> *)blockedEventTypes source:(NSString *)source
{
    // UUID in callbackMap = programmatic -> resolve promise; else = UI-initiated -> emit event.
    NSArray *sessionIds = [self.activeCalls allKeys];
    for (NSString *sessionId in sessionIds) {
        NSMutableArray *pendingEmits = self.activeCalls[sessionId][@"pendingActivateAudioSessionEmits"];
        if (!pendingEmits || pendingEmits.count == 0) continue;

        NSArray *pendingItems = [pendingEmits copy];
        NSMutableArray *remainingItems = [NSMutableArray array];
        for (NSDictionary *item in pendingItems) {
            NSString *uuidStr = item[@"uuid"];
            NSString *eventType = item[@"type"];

            // Keep events for the next stage if this callback should not handle them.
            if ([blockedEventTypes containsObject:eventType]) {
                if ([eventType isEqualToString:@"answer"]) {
                    [self logMessage:[NSString stringWithFormat:@"%@: keeping answer queued for CallKit audio activation; sessionId=%@ actionUUID=%@", source, sessionId, uuidStr]];
                }
                [remainingItems addObject:item];
                continue;
            }

            if ([eventType isEqualToString:@"answer"]) {
                // Answered and CallKit activated the audio session: the call's media can be created now
                self.activeCalls[sessionId][@"answerActivationCompleted"] = @YES;
                [self logMessage:[NSString stringWithFormat:@"%@: answer audio is ready; sessionId=%@ actionUUID=%@", source, sessionId, uuidStr]];
                [self _settleAnswerWaitersForSessionId:sessionId errorMessage:nil];
            }

            if (self.activeCalls[sessionId][@"callbackMap"][uuidStr]) {
                // Programmatic action: resolve the JS promise only.
                if ([eventType isEqualToString:@"answer"]) {
                    [self logMessage:[NSString stringWithFormat:@"%@: programmatic answer; no CallKit UI answer event; sessionId=%@", source, sessionId]];
                }
                [self resolveCommandForSessionId:sessionId actionUUIDString:uuidStr];
            } else if ([eventType isEqualToString:@"answer"]) {
                if ([callbackIds[@"answer"] count] == 0 || !self.commandDelegate) {
                    [self logMessage:[NSString stringWithFormat:@"%@: queuing CallKit UI answer until a JavaScript listener registers; sessionId=%@", source, sessionId]];
                    NSMutableDictionary *response = [@{ @"type": PENDING_RESPONSE_ANSWER, @"sessionId": sessionId } mutableCopy];
                    response[@"callData"] = [self.activeCalls[sessionId][@"callData"] copy];
                    [pendingCallResponses addObject:response];
                } else {
                    [self logMessage:[NSString stringWithFormat:@"%@: sending CallKit UI answer to JavaScript; sessionId=%@", source, sessionId]];
                    [self triggerCordovaEventForCallResponse:@"answer" sessionId:sessionId];
                }
            } else if ([eventType isEqualToString:@"sendCall"]) {
                // UI-initiated (recents): emit to sendCall event listeners.
                id callDataValue = self.activeCalls[sessionId][@"pendingStartCallData"];
                NSDictionary *callData = [callDataValue isKindOfClass:[NSDictionary class]] ? callDataValue : nil;
                if (callData == nil) {
                    [self logMessage:[NSString stringWithFormat:@"%@: pendingStartCallData was nil in activeCalls for sessionId=%@; skipping sendCall emit", source, sessionId]];
                    continue;
                }
                [self.activeCalls[sessionId] removeObjectForKey:@"pendingStartCallData"];
                if ([callbackIds[@"sendCall"] count] == 0) {
                    pendingCallFromRecents = callData;
                } else {
                    for (id callbackId in callbackIds[@"sendCall"]) {
                        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:callData];
                        [pluginResult setKeepCallbackAsBool:YES];
                        [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                    }
                }
            } else {
                // UI-initiated action: emit to event listeners only.
                NSDictionary *resultDict = @{ @"message": [NSString stringWithFormat:@"%@ event called successfully", eventType], @"sessionId": sessionId };
                for (id callbackId in callbackIds[eventType]) {
                    CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }
            }
        }

        // Keep unhandled events for the next callback stage.
        [pendingEmits setArray:remainingItems];
    }
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession
{
    BOOL activatedByFallback = manualAudioSessionActivation && callKitAudioSessionActive;
    manualAudioSessionActivation = NO;
    if (activatedByFallback) {
        // WebRTC was already started by the unhold fallback; still deliver callbacks queued since then.
        [self logMessage:@"didActivateAudioSession: CallKit activated audio after the unhold fallback"];
    } else {
        NSString *routeOnActivate = ([[AVAudioSession sharedInstance].currentRoute.outputs count] > 0)
            ? [AVAudioSession sharedInstance].currentRoute.outputs[0].portType : @"none";
        [self logMessage:[NSString stringWithFormat:@"didActivateAudioSession: route=%@, category=%@, mode=%@",
            routeOnActivate,
            [AVAudioSession sharedInstance].category,
            [AVAudioSession sharedInstance].mode]];
        [[RTCAudioSession sharedInstance] audioSessionDidActivate:audioSession];
        [RTCAudioSession sharedInstance].isAudioEnabled = YES;
        monitorAudioRouteChange = YES;
        callKitAudioSessionActive = YES;
    }

    // Stage 1: handle answer/unhold immediately after CallKit activates the audio session.
    // sendCall stays queued and is handled after WebRTC audio starts.
    NSSet<NSString *> *blockedEventTypes = [NSSet setWithObjects:@"sendCall", nil];
    [self processPendingActivateEmitsSkippingTypes:blockedEventTypes source:@"didActivateAudioSession"];
}

// RTCAudioSessionDelegate — fires on the WebRTC audio thread once the audio unit
// has started and the ADM is fully initialized.
- (void)audioSessionDidStartPlayOrRecord:(RTCAudioSession *)session
{
    // Callbacks must reach JS on the main thread.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self logMessage:@"audioSessionDidStartPlayOrRecord: WebRTC ADM ready, emitting deferred activate callbacks"];

        // Stage 2: once WebRTC audio unit starts, handle sendCall.
        NSSet<NSString *> *blockedEventTypes = [NSSet setWithObjects:@"unhold", @"answer", nil];
        [self processPendingActivateEmitsSkippingTypes:blockedEventTypes source:@"audioSessionDidStartPlayOrRecord"];
    });
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession
{
    NSString *routeOnDeactivate = ([[AVAudioSession sharedInstance].currentRoute.outputs count] > 0)
        ? [AVAudioSession sharedInstance].currentRoute.outputs[0].portType : @"none";
    [self logMessage:[NSString stringWithFormat:@"didDeactivateAudioSession: route=%@",
        routeOnDeactivate]];
    [RTCAudioSession sharedInstance].isAudioEnabled = NO;
    [[RTCAudioSession sharedInstance] audioSessionDidDeactivate:audioSession];
    monitorAudioRouteChange = NO;
    callKitAudioSessionActive = NO;
    manualAudioSessionActivation = NO;

    // Process deferred callbacks for didDeactivateAudioSession (hold, hangup/endCall).

    // Collect terminating sessions (those with a pending "hangup" emit) to handle separately.
    NSMutableArray *terminatingSessions = [NSMutableArray array];
    for (NSString *sessionId in self.activeCalls) {
        NSArray *pendingEmits = self.activeCalls[sessionId][@"pendingDeactivateAudioSessionEmits"];
        if (pendingEmits && [[pendingEmits valueForKey:@"type"] containsObject:@"hangup"]) {
            [terminatingSessions addObject:sessionId];
        }
    }

    // Non-terminating sessions: process hold emits.
    // UUID in callbackMap = programmatic → resolve promise; else = UI-initiated → emit event.
    for (NSString *sessionId in self.activeCalls) {
        if ([terminatingSessions containsObject:sessionId]) continue;
        NSMutableArray *pendingEmits = self.activeCalls[sessionId][@"pendingDeactivateAudioSessionEmits"];
        if (!pendingEmits || pendingEmits.count == 0) continue;
        NSArray *pendingEmitsSnapshot = [pendingEmits copy];
        [pendingEmits removeAllObjects];
        for (NSDictionary *item in pendingEmitsSnapshot) {
            NSString *uuidStr = item[@"uuid"];
            NSString *eventType = item[@"type"];
            if (self.activeCalls[sessionId][@"callbackMap"][uuidStr]) {
                [self resolveCommandForSessionId:sessionId actionUUIDString:uuidStr];
            } else {
                NSDictionary *resultDict = @{ @"message": [NSString stringWithFormat:@"%@ event called successfully", eventType], @"sessionId": sessionId };
                for (id callbackId in callbackIds[eventType]) {
                    CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }
            }
        }
    }

    // Terminating sessions: emit hangup, resolve endCall promise if programmatic, then tear down.
    for (NSString *sessionId in terminatingSessions) {
        NSMutableArray *pendingEmits = self.activeCalls[sessionId][@"pendingDeactivateAudioSessionEmits"];
        NSArray *pendingEmitsSnapshot = [pendingEmits copy];
        [pendingEmits removeAllObjects];
        for (NSDictionary *item in pendingEmitsSnapshot) {
            NSString *uuidStr = item[@"uuid"];
            NSString *eventType = item[@"type"];
            if ([eventType isEqualToString:@"hangup"]) {
                // Always emit hangup to listeners, and additionally resolve the endCall JS promise if programmatic.
                for (id callbackId in callbackIds[@"hangup"]) {
                    NSDictionary *resultDict = @{ @"message": @"hangup event called successfully", @"sessionId": sessionId };
                    CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }
                if (self.activeCalls[sessionId][@"callbackMap"][uuidStr]) {
                    [self resolveCommandForSessionId:sessionId actionUUIDString:uuidStr];
                }
            } else {
                if (self.activeCalls[sessionId][@"callbackMap"][uuidStr]) {
                    [self resolveCommandForSessionId:sessionId actionUUIDString:uuidStr];
                } else {
                    NSDictionary *resultDict = @{ @"message": [NSString stringWithFormat:@"%@ event called successfully", eventType], @"sessionId": sessionId };
                    for (id callbackId in callbackIds[eventType]) {
                        CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
                        [pluginResult setKeepCallbackAsBool:YES];
                        [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                    }
                }
            }
        }
        [self rejectPendingCommandsForSessionId:sessionId];
        [self _removeEndedCallForSessionId:sessionId];
    }

    // Once all calls have ended, reset the audio session to a mixing-friendly state
    // so subsequent media playback behaves normally and getAudioRoute reflects reality.
    if (self.callController.callObserver.calls.count == 0) {
        [self teardownAudioSession];
    }
}

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action
{
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    if (!sessionId) {
        [self logMessage:[NSString stringWithFormat:@"performAnswerCallAction: no matching session; failing answer; callUUID=%@ actionUUID=%@", action.callUUID, action.UUID]];
        [action fail];
        return;
    }
    [self setupAudioSession];
    [action fulfill];

    BOOL programmatic = self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString] != nil;
    [self logMessage:[NSString stringWithFormat:@"performAnswerCallAction: fulfilled %@ answer; %@; sessionId=%@ callUUID=%@ actionUUID=%@",
        programmatic ? @"app-requested" : @"CallKit UI",
        callKitAudioSessionActive ? @"reusing active audio session" : @"waiting for CallKit audio activation",
        sessionId, action.callUUID, action.UUID]];
    // Defer the answer callback until didActivateAudioSession so that JsSIP's gUM
    // runs only after the audio session is fully active and owned by CallKit.
    [self.activeCalls[sessionId][@"pendingActivateAudioSessionEmits"] addObject:@{@"uuid": action.UUID.UUIDString, @"type": @"answer"}];
    if (callKitAudioSessionActive) {
        // e.g. answering while another call is active: CallKit keeps the audio session active and
        // didActivateAudioSession will not fire for this call, so handle the answer now.
        [self processPendingActivateEmitsSkippingTypes:[NSSet setWithObjects:@"sendCall", nil] source:@"performAnswerCallAction"];
    }

    UIApplication *app = [UIApplication sharedApplication];
    bgTask = [app beginBackgroundTaskWithExpirationHandler:^{
        // Have iOS kill the background task after 30s, we don't want this to run
        [self logMessage:[NSString stringWithFormat:@"performAnswerCallAction: iOS expired the answer background task; sessionId=%@", sessionId]];
        [self _endBackgroundTask];
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(29 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self logMessage:[NSString stringWithFormat:@"performAnswerCallAction: ending answer background task after 29 seconds; sessionId=%@", sessionId]];
        [self _endBackgroundTask];
    });
}

- (void)provider:(CXProvider *)provider timedOutPerformingAction:(CXAction *)action
{
    if ([action isKindOfClass:[CXSetHeldCallAction class]]) {
        CXSetHeldCallAction *heldAction = (CXSetHeldCallAction *)action;
        NSString *sessionId = [self sessionIdForUUID:heldAction.callUUID];
        NSMutableDictionary *entry = sessionId ? self.activeCalls[sessionId] : nil;
        if ([entry[@"recoveryActionUUID"] isEqual:action.UUID]) {
            [entry removeObjectForKey:@"recoveryActionUUID"];
        }
    } else if ([action isKindOfClass:[CXAnswerCallAction class]]) {
        CXAnswerCallAction *answerAction = (CXAnswerCallAction *)action;
        NSString *sessionId = [self sessionIdForUUID:answerAction.callUUID];
        [self logMessage:[NSString stringWithFormat:@"CallKit timed out performing answer; sessionId=%@ callUUID=%@ actionUUID=%@", sessionId, answerAction.callUUID, answerAction.UUID]];
    }
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action
{
    [self logMessage:@"performEndCallAction"];
    [self stopKeepAlive:nil];
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    if (!sessionId) {
        [self logMessage:@"performEndCallAction: no sessionId found for UUID, fulfilling action"];
        [action fulfill];
        return;
    }
    CXCall *call = [self callForSessionId:sessionId];
    if ([self _hasPendingAnswerEmitForSessionId:sessionId]) {
        [self logMessage:[NSString stringWithFormat:@"performEndCallAction: call ended with answer still awaiting audio activation; sessionId=%@ callUUID=%@", sessionId, action.callUUID]];
    }
    self.activeCalls[sessionId][@"pendingEnd"] = @YES;
    self.activeCalls[sessionId][@"pendingAnswer"] = @NO;
    [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
    BOOL answerActivated = [self.activeCalls[sessionId][@"answerActivationCompleted"] boolValue];
    if(call || answerActivated) {
        if(call.hasConnected || answerActivated) {
            // Defer the hangup event and endCall promise resolution to didDeactivateAudioSession
            // so that audio is fully torn down before JS is notified.
            [self.activeCalls[sessionId][@"pendingDeactivateAudioSessionEmits"] addObject:@{@"uuid": action.UUID.UUIDString, @"type": @"hangup"}];

            // If another call is still active, CallKit keeps the shared audio session active and
            // didDeactivateAudioSession will not fire for this ended call. Flush this session now
            // so hangup/endCall callbacks don't remain pending indefinitely.
            BOOL hasOtherActiveCall = NO;
            for (CXCall *observedCall in self.callController.callObserver.calls) {
                if (![observedCall.UUID isEqual:action.callUUID] && !observedCall.hasEnded) {
                    hasOtherActiveCall = YES;
                    break;
                }
            }
            if (hasOtherActiveCall) {
                [self logMessage:[NSString stringWithFormat:@"performEndCallAction: ending session %@ while another call remains active, flushing pending deactivate emits immediately", sessionId]];

                // didDeactivateAudioSession won't fire while another call remains active,
                // so emit hangup now for this ended session.
                for (id callbackId in callbackIds[@"hangup"]) {
                    NSDictionary *resultDict = @{ @"message": @"hangup event called successfully", @"sessionId": sessionId };
                    CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
                    [pluginResult setKeepCallbackAsBool:YES];
                    [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
                }

                // Resolve the programmatic endCall promise before rejecting remaining callbacks.
                if (self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString]) {
                    [self resolveCommandForSessionId:sessionId actionUUIDString:action.UUID.UUIDString];
                }

                [self rejectPendingCommandsForSessionId:sessionId];
                [self _removeEndedCallForSessionId:sessionId];
            }
        } else {
            if ([callbackIds[@"reject"] count] == 0 || !self.commandDelegate) {
                [self logMessage:[NSString stringWithFormat:@"performEndCallAction: call ended before connection; queuing reject until a JavaScript listener registers; sessionId=%@", sessionId]];
                // Snapshot the payload before teardown removes the active call.
                NSMutableDictionary *pendingResponse = [@{
                    @"type": PENDING_RESPONSE_REJECT,
                    @"sessionId": sessionId
                } mutableCopy];
                pendingResponse[@"callData"] = [self.activeCalls[sessionId][@"callData"] copy];
                [pendingCallResponses addObject:pendingResponse];
            } else {
                [self logMessage:[NSString stringWithFormat:@"performEndCallAction: call ended before connection; sending reject to JavaScript; sessionId=%@", sessionId]];
                [self triggerCordovaEventForCallResponse:@"reject" sessionId:sessionId];
            }
            // Resolve the programmatic endCall promise immediately — didDeactivateAudioSession
            // will never fire for a call that was never connected.
            if (self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString]) {
                [self resolveCommandForSessionId:sessionId actionUUIDString:action.UUID.UUIDString];
            }
            [self rejectPendingCommandsForSessionId:sessionId];
            [self _removeEndedCallForSessionId:sessionId]; // clear out the call once it's ended
        }
    } else {
        // Race: CallKit can invoke performEndCallAction after the call has already disappeared
        // (e.g. near-simultaneous SIP/CallKit teardown). If this was a programmatic endCall,
        // resolve it now so JS does not wait indefinitely.
        [self logMessage:[NSString stringWithFormat:@"performEndCallAction: call no longer visible to CallKit and answer audio not ready; clearing sessionId=%@", sessionId]];
        if (self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString]) {
            [self resolveCommandForSessionId:sessionId actionUUIDString:action.UUID.UUIDString];
        }
        // Also tear down the session so no stale state / pending promises remain.
        [self rejectPendingCommandsForSessionId:sessionId];
        [self _removeEndedCallForSessionId:sessionId];
    }
    monitorAudioRouteChange = NO;
    [action fulfill];
}

- (void)triggerCordovaEventForCallResponse:(NSString*) response sessionId:(NSString*)sessionId {
    [self sendCordovaEventForCallResponse:response callData:self.activeCalls[sessionId][@"callData"]];
}

- (void)sendCordovaEventForCallResponse:(NSString *)response callData:(NSString *)callData {
    if ([@[@"answer", @"reject"] containsObject:response]) {
        for (id callbackId in callbackIds[response]) {
            CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:callData];
            [pluginResult setKeepCallbackAsBool:YES];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
        }
    }
}

- (void)provider:(CXProvider *)provider performSetMutedCallAction:(CXSetMutedCallAction *)action
{
    BOOL isMuted = action.muted;
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    if (!sessionId) {
        [self logMessage:[NSString stringWithFormat:@"performSetMutedCallAction: no sessionId found for callUUID=%@, actionUUID=%@, ignoring %@ event", action.callUUID.UUIDString, action.UUID.UUIDString, isMuted ? @"mute" : @"unmute"]];
        [action fulfill];
        return;
    }
    [self logMessage:[NSString stringWithFormat:@"CallKit performSetMutedCallAction received %@ event, sessionId=%@, actionUUID=%@", isMuted ? @"mute" : @"unmute", sessionId, action.UUID.UUIDString]];

    if (self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString]) {
        [action fulfill];

        // Programmatic mute/unmute: resolve the JS promise only.
        [self resolveCommandForSessionId:sessionId actionUUIDString:action.UUID.UUIDString];
        return;
    }

    // UI-initiated mute/unmute: emit to event listeners only.
    BOOL allowUnmute = [self.activeCalls[sessionId][@"allowUnmute"] boolValue];
    if (!isMuted && !allowUnmute) {
        // If this is an unmute request and allowUnmute is NO for this session, fail the action.
        [action fail];

        [self logMessage:@"performSetMutedCallAction: allowUnmute is NO, reject unmute action"];
        return;
    } else {
        [action fulfill];

        for (id callbackId in callbackIds[isMuted ? @"mute" : @"unmute"]) {
            [self logMessage:[NSString stringWithFormat:@"Sending %@ event to JS", isMuted ? @"mute" : @"unmute"]];
            NSDictionary *resultDict = @{ @"message": [NSString stringWithFormat:@"%@ event called successfully", isMuted ? @"mute" : @"unmute"], @"sessionId": sessionId };
            CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
            [pluginResult setKeepCallbackAsBool:YES];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
        }
    }
}

- (void)provider:(CXProvider *)provider performPlayDTMFCallAction:(CXPlayDTMFCallAction *)action
{
    [self logMessage:@"DTMF Event"];
    NSString *digits = action.digits;
    [action fulfill];
    for (id callbackId in callbackIds[@"DTMF"]) {
        CDVPluginResult* pluginResult = nil;
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:digits];
        [pluginResult setKeepCallbackAsBool:YES];
        [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
    }
}

- (void)provider:(CXProvider *)provider performSetHeldCallAction:(CXSetHeldCallAction *)action
{
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    CXCall *call = [self callForUUID:action.callUUID];
    BOOL isOnHold = action.onHold;
    [self logMessage:[NSString stringWithFormat:@"Callkit performSetHeldCallAction received %@ event, callkit says: %@, sessionId: %@", isOnHold ? @"hold" : @"unhold", [call isOnHold] ? @"on hold" : @"not on hold", sessionId]];
    if (!sessionId) {
        [self logMessage:[NSString stringWithFormat:@"performSetHeldCallAction: no sessionId found for callUUID %@, ignoring %@ event", action.callUUID.UUIDString, isOnHold ? @"hold" : @"unhold"]];
        [action fulfill];
        return;
    }
    NSMutableDictionary *entry = self.activeCalls[sessionId];
    NSString *pendingEmitKey = isOnHold ? @"pendingDeactivateAudioSessionEmits" : @"pendingActivateAudioSessionEmits";
    [entry[pendingEmitKey] addObject:@{@"uuid": action.UUID.UUIDString, @"type": isOnHold ? @"hold" : @"unhold"}];
    BOOL programmatic = entry[@"callbackMap"][action.UUID.UUIDString] != nil;
    // A prior hold action may be fulfilled before the observer reflects that state.
    BOOL wasHeld = entry[@"lastHoldState"] ? [entry[@"lastHoldState"] boolValue] : call.isOnHold;
    entry[@"lastHoldState"] = @(isOnHold);
    if (!isOnHold || programmatic) {
        [entry removeObjectForKey:@"resumeAfterOtherAppCallEnds"];
        [entry removeObjectForKey:@"recoveryActionUUID"];
        [entry removeObjectForKey:@"ringingInterruptionUUIDs"];
    } else if (!wasHeld) {
        // Check the snapshot in case the provider action arrives before the external observer callback.
        for (CXCall *other in self.callController.callObserver.calls) {
            if (other.hasEnded || other.isOnHold || [self.dummyCallUUIDs containsObject:other.UUID] ||
                [self sessionIdForUUID:other.UUID]) continue;
            [self.otherAppCallUUIDs addObject:other.UUID];
            if (other.hasConnected || other.isOutgoing) {
                entry[@"resumeAfterOtherAppCallEnds"] = @YES;
                [entry removeObjectForKey:@"ringingInterruptionUUIDs"];
                break;
            }
            // Hold & Accept can hold our call before the incoming call connects.
            NSMutableSet<NSUUID *> *ringing = entry[@"ringingInterruptionUUIDs"] ?: [NSMutableSet set];
            [ringing addObject:other.UUID];
            entry[@"ringingInterruptionUUIDs"] = ringing;
        }
    }
    [action fulfill];
    if (!isOnHold) {
        NSString *actionUUID = action.UUID.UUIDString;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(UNHOLD_AUDIO_ACTIVATION_TIMEOUT * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self _activateAudioSessionIfCallKitDidNotForSessionId:sessionId unholdActionUUID:actionUUID attempt:0];
        });
    }
}

- (void)_activateAudioSessionIfCallKitDidNotForSessionId:(NSString *)sessionId unholdActionUUID:(NSString *)actionUUID attempt:(NSUInteger)attempt
{
    NSMutableDictionary *entry = self.activeCalls[sessionId];
    if (!entry || [entry[@"pendingEnd"] boolValue]) return;
    // Removed from pending emits once didActivateAudioSession handles it.
    if (![[entry[@"pendingActivateAudioSessionEmits"] valueForKey:@"uuid"] containsObject:actionUUID]) return;
    CXCall *call = [self callForUUID:entry[@"callUUID"]];
    // lastHoldState catches a newer hold before the call observer reflects it.
    if (!call || call.hasEnded || call.isOnHold || [entry[@"lastHoldState"] boolValue]) return;
    if (callKitAudioSessionActive) {
        // Audio is already active, so no activation will arrive to deliver this unhold.
        [self logMessage:[NSString stringWithFormat:@"unhold: audio already active, delivering pending callbacks; sessionId=%@", sessionId]];
        [self processPendingActivateEmitsSkippingTypes:[NSSet setWithObjects:@"sendCall", nil] source:@"unholdActivationFallback"];
        return;
    }

    [self logMessage:[NSString stringWithFormat:@"unhold: CallKit has not activated audio, activating it (attempt %lu of %lu); sessionId=%@",
        (unsigned long)attempt + 1, (unsigned long)UNHOLD_AUDIO_ACTIVATION_RETRY_COUNT + 1, sessionId]];
    NSError *error = nil;
    if (![[AVAudioSession sharedInstance] setActive:YES error:&error]) {
        if (attempt >= UNHOLD_AUDIO_ACTIVATION_RETRY_COUNT) {
            [self logMessage:[NSString stringWithFormat:@"unhold: audio session activation failed, giving up; sessionId=%@ error=%@", sessionId, error]];
            return;
        }
        NSTimeInterval delay = UNHOLD_AUDIO_ACTIVATION_RETRY_DELAYS[attempt];
        [self logMessage:[NSString stringWithFormat:@"unhold: audio session activation failed, retrying in %.1fs; sessionId=%@ error=%@", delay, sessionId, error]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self _activateAudioSessionIfCallKitDidNotForSessionId:sessionId unholdActionUUID:actionUUID attempt:attempt + 1];
        });
        return;
    }
    [self provider:self.provider didActivateAudioSession:[AVAudioSession sharedInstance]];
    manualAudioSessionActivation = YES;
}

// CXCallObserverDelegate. CallKit never unholds our call when another app's call ends, so do it here.
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call
{
    // Dummy calls are reported outside activeCalls and remain ours through their end notification.
    if ([self.dummyCallUUIDs containsObject:call.UUID]) {
        if (call.hasEnded) [self.dummyCallUUIDs removeObject:call.UUID];
        return;
    }
    // Other plugin calls are in activeCalls before CallKit sees them.
    if (!call.hasEnded) {
        if ([self sessionIdForUUID:call.UUID]) return;
        [self.otherAppCallUUIDs addObject:call.UUID];
    }
    if (![self.otherAppCallUUIDs containsObject:call.UUID] || (!call.hasConnected && !call.hasEnded)) return;
    for (NSMutableDictionary *entry in self.activeCalls.allValues) {
        NSMutableSet<NSUUID *> *ringing = entry[@"ringingInterruptionUUIDs"];
        if (![ringing containsObject:call.UUID]) continue;
        [ringing removeObject:call.UUID];
        if (call.hasConnected) entry[@"resumeAfterOtherAppCallEnds"] = @YES;
        if (call.hasConnected || ringing.count == 0) [entry removeObjectForKey:@"ringingInterruptionUUIDs"];
    }
    if (!call.hasEnded) return;
    [self.otherAppCallUUIDs removeObject:call.UUID];
    [self logMessage:[NSString stringWithFormat:@"callObserver: other app's call ended; callUUID=%@", call.UUID.UUIDString]];
    [self _resumeCallHeldForOtherAppCallMatchingUUID:nil allowRetry:YES];
}

- (void)_resumeCallHeldForOtherAppCallMatchingUUID:(NSUUID *)expectedUUID allowRetry:(BOOL)allowRetry
{
    NSString *heldSessionId = nil;
    NSUUID *heldCallUUID = nil;
    for (CXCall *observedCall in self.callController.callObserver.calls) {
        if (observedCall.hasEnded || [self.dummyCallUUIDs containsObject:observedCall.UUID]) continue;
        NSString *sessionId = [self sessionIdForUUID:observedCall.UUID];
        if (!observedCall.isOnHold) {
            [self logMessage:[NSString stringWithFormat:@"callObserver: not resuming held call; another call is still active; callUUID=%@ sessionId=%@", observedCall.UUID.UUIDString, sessionId]];
            return;
        }
        if (sessionId && [self.activeCalls[sessionId][@"resumeAfterOtherAppCallEnds"] boolValue]) {
            if (heldSessionId) {
                [self logMessage:@"callObserver: not resuming; more than one call was held by CallKit"];
                return;
            }
            heldSessionId = sessionId;
            heldCallUUID = observedCall.UUID;
        }
    }
    if (!heldSessionId || (expectedUUID && ![heldCallUUID isEqual:expectedUUID])) return;
    NSMutableDictionary *entry = self.activeCalls[heldSessionId];
    if (entry[@"recoveryActionUUID"] || [entry[@"pendingEnd"] boolValue]) return;

    [self logMessage:[NSString stringWithFormat:@"callObserver: resuming call held by CallKit; sessionId=%@", heldSessionId]];
    CXSetHeldCallAction *unholdAction = [[CXSetHeldCallAction alloc] initWithCallUUID:heldCallUUID onHold:NO];
    entry[@"recoveryActionUUID"] = unholdAction.UUID;
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:unholdAction];
    // Not in callbackMap, so performSetHeldCallAction treats it as UI-initiated and emits "unhold" to JS
    // after didActivateAudioSession.
    [self.callController requestTransaction:transaction completion:^(NSError * _Nullable error) {
        if (error != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSMutableDictionary *current = self.activeCalls[heldSessionId];
                if (current != entry || ![current[@"recoveryActionUUID"] isEqual:unholdAction.UUID]) return;
                [current removeObjectForKey:@"recoveryActionUUID"];
                [self logMessage:[NSString stringWithFormat:@"callObserver: resume failed; sessionId=%@ error=%@", heldSessionId, error.localizedDescription]];
                if (allowRetry) {
                    [self _resumeCallHeldForOtherAppCallMatchingUUID:heldCallUUID allowRetry:NO];
                }
            });
        }
    }];
}

- (void)provider:(CXProvider *)provider performSetGroupCallAction:(CXSetGroupCallAction *)action
{
    NSString *sessionId = [self sessionIdForUUID:action.callUUID];
    if (!sessionId) {
        [self logMessage:[NSString stringWithFormat:@"performSetGroupCallAction: no sessionId found for callUUID %@", action.callUUID.UUIDString]];
        [action fulfill];
        return;
    }

    BOOL isGrouping = action.callUUIDToGroupWith != nil;
    [self logMessage:[NSString stringWithFormat:@"performSetGroupCallAction: group action callback for sessionId: %@", sessionId]];
    [action fulfill];

    if (isGrouping) {
        if (self.activeCalls[sessionId][@"callbackMap"][action.UUID.UUIDString]) {
            [self resolveCommandForSessionId:sessionId actionUUIDString:action.UUID.UUIDString];
            return;
        }
        NSDictionary *resultDict = @{
            @"message": @"group event called successfully",
            @"groupedWithSessionId": sessionId ?: [NSNull null]
        };
        for (id callbackId in callbackIds[@"group"]) {
            CDVPluginResult *pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:resultDict];
            [pluginResult setKeepCallbackAsBool:YES];
            [self.commandDelegate sendPluginResult:pluginResult callbackId:callbackId];
        }
    }
}

- (void) dismissRingingCall:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"dismissRingingCall"];

    NSString *sessionId = [command.arguments objectAtIndex:0];
    BOOL didDismiss = [self _dismissRingingCall:sessionId];
    CDVPluginResult* pluginResult = nil;
    if (didDismiss) {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                          messageAsString:@"dismissRingingCall event called successfully"];
    } else {
        pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK
                                          messageAsString:@"No ringing call to dismiss"];
    }

    [self.commandDelegate sendPluginResult:pluginResult callbackId:command.callbackId];
}

// Internal method that can be called from within the plugin
- (BOOL)_dismissRingingCall:(NSString *)sessionId {
    if (![sessionId isKindOfClass:[NSString class]] || sessionId.length == 0) {
        [self logMessage:@"dismissRingingCall: ignoring dismiss with missing or invalid sessionId"];
        return NO;
    }
    CXCall *call = [self callForSessionId:sessionId];
    if ([self.activeCalls[sessionId][@"answerActivationCompleted"] boolValue]) {
        [self logMessage:[NSString stringWithFormat:@"dismissRingingCall: ignoring dismiss because answer audio is already ready; sessionId=%@", sessionId]];
        return NO;
    }
    if ((call && !call.hasConnected) || (!call && [self.activeCalls[sessionId][@"reportSucceeded"] boolValue])) {
        NSUUID *callUUID = call.UUID ?: self.activeCalls[sessionId][@"callUUID"];
        [self logMessage:[NSString stringWithFormat:@"dismissRingingCall: ending unanswered incoming call; sessionId=%@ callUUID=%@", sessionId, callUUID]];
        [self.provider reportCallWithUUID:callUUID endedAtDate:nil reason:CXCallEndedReasonRemoteEnded];
        [self rejectPendingCommandsForSessionId:sessionId];
        [self _removeEndedCallForSessionId:sessionId];
        return YES;
    } else if (self.activeCalls[sessionId] && !call) {
        // The activeCalls entry exists but CallKit hasn't registered it yet
        // (reportNewIncomingCallWithUUID completion hasn't fired).
        // Flag it so the completion block ends the call immediately once registered.
        [self logMessage:[NSString stringWithFormat:@"_dismissRingingCall: call not yet registered with CallKit, setting pendingDismiss for sessionId: %@", sessionId]];
        self.activeCalls[sessionId][@"pendingDismiss"] = @YES;
        self.activeCalls[sessionId][@"pendingAnswer"] = @NO;
        [self.endedSessionIds addObject:sessionId];
        [self _settleAnswerWaitersForSessionId:sessionId errorMessage:ANSWER_ERROR_CALL_ENDED];
        return YES;
    }
    if (!self.activeCalls[sessionId] && !call) {
        [self logMessage:[NSString stringWithFormat:@"dismissRingingCall: no known call; recording dismiss to block a later push or answer; sessionId=%@", sessionId]];
        [self.endedSessionIds addObject:sessionId];
        return YES;
    }
    [self logMessage:[NSString stringWithFormat:@"dismissRingingCall: ignoring dismiss because call is already connected; sessionId=%@", sessionId]];
    return NO;
}

// Reports a dummy incoming call with a random UUID and immediately ends it.
// Must be called when a VoIP push is received but the payload is malformed or stale,
// because iOS 13+ will terminate the app if no call is reported.
- (void)_reportAndEndDummyCallWithCompletion:(void (^)(void))completion {
    [self logMessage:@"_reportAndEndDummyCall: reporting dummy call for discarded VoIP push"];
    NSUUID *dummyUUID = [[NSUUID alloc] init];
    [self.dummyCallUUIDs addObject:dummyUUID];
    CXHandle *handle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:@"Unknown"];
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = handle;
    callUpdate.localizedCallerName = nil;
    [self.provider reportNewIncomingCallWithUUID:dummyUUID update:callUpdate completion:^(NSError * _Nullable error) {
        if (error != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.dummyCallUUIDs removeObject:dummyUUID];
            });
            [self logMessage:[NSString stringWithFormat:@"_reportAndEndDummyCall: failed to report dummy incoming call: %@", error.localizedDescription]];
        } else {
            [self.provider reportCallWithUUID:dummyUUID endedAtDate:nil reason:CXCallEndedReasonFailed];
            [self logMessage:[NSString stringWithFormat:@"discarded VoIP push: reported and ended dummy CallKit call; callUUID=%@", dummyUUID]];
        }
        completion();
    }];
}

// Creates a new activeCalls entry with all required keys pre-initialized.
- (NSMutableDictionary *)newActiveCallEntryWithUUID:(NSUUID *)callUUID {
    return [@{
        @"callUUID": callUUID,
        @"callbackMap": [NSMutableDictionary dictionary],
        @"pendingStartCallData": [NSNull null],
        @"pendingActivateAudioSessionEmits": [NSMutableArray array],
        @"pendingDeactivateAudioSessionEmits": [NSMutableArray array],
        @"pendingDismiss": @NO,
        @"pendingEnd": @NO,
        @"pendingEndAfterReport": @NO,
        @"isOutgoing": @NO,
        @"reportInFlight": @NO,
        @"reportSucceeded": @NO,
        @"pendingAnswer": @NO,
        @"answerRequested": @NO,
        @"answerActivationCompleted": @NO,
        @"answerWaiters": [NSMutableArray array],
        @"allowUnmute": @YES
    } mutableCopy];
}

// Returns the Callkit CXCall instance for a CallUUID
- (CXCall *)callForUUID:(NSUUID *)callUUID {
    if (!callUUID) return nil;
    NSArray<CXCall *> *calls = self.callController.callObserver.calls;
    for (CXCall *call in calls) {
        if ([call.UUID isEqual:callUUID]) {
            return call;
        }
    }
    return nil;
}

// Returns the Callkit CXCall instance for a sessionId
- (CXCall *)callForSessionId:(NSString *)sessionId {
    if (!sessionId) return nil;

    NSMutableDictionary *call = self.activeCalls[sessionId];
    if (!call) return nil;

    NSUUID *callUUID = call[@"callUUID"];
    if (!callUUID) return nil;

    return [self callForUUID:callUUID];
}

// Maps the callkit internal callUUID with the facetalk sessionId
// Needed because any actions from callkit UI returns only callkit internal callUUID
- (nullable NSString *)sessionIdForUUID:(NSUUID *)callUUID {
    if (!callUUID) return nil;

    for (NSString *sessionId in self.activeCalls) {
        if ([self.activeCalls[sessionId][@"callUUID"] isEqual:callUUID]) {
            return sessionId;
        }
    }
    return nil;
}

- (void) log:(CDVInvokedUrlCommand*)command
{
    NSString* message = [command.arguments objectAtIndex:0];
    if (message != nil && [message length] > 0) {
        [self logMessage:message];
    }
}

-(void) _keepWKWebViewActive:(NSTimer*) timer {
    id webView = self.bridge.webViewEngine.engineWebView;
    if ([webView isKindOfClass:[WKWebView class]]) {
        [self logMessage:@"keepingAlive"];
        WKWebView *wkWebView = webView;
        [wkWebView evaluateJavaScript:@"1+1" completionHandler:nil];
    }
}

// Manually call to keep the JS alive
- (void) keepAlive:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"keepAlive"];
    [self startKeepAliveInterval];
}

// Manually call to stop keeping JS alive
- (void) stopKeepAlive:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"stopKeepAlive"];
    [self stopKeepAliveInterval];
}

// Keeps the JS alive with default interval
- (void) startKeepAliveInterval
{
    [self startKeepAliveInterval:0.2];
}

// Keeps the JS alive with a defined interval
- (void) startKeepAliveInterval:(double)interval;
{
    // Invalidate any existing timer
    [keepAlive invalidate];
    keepAlive = nil;

    // defaults to 200ms
    if (interval <= 0) {
        interval = 0.2;
    }

    [self _keepWKWebViewActive:nil];
    keepAlive = [NSTimer scheduledTimerWithTimeInterval:interval
                                     target:self
                                     selector:@selector(_keepWKWebViewActive:)
                                     userInfo:nil
                                     repeats:YES];

    // Every 29 seconds check whether CallKit still has active calls.
    // If there are none, stop the keep-alive so it doesn't run indefinitely in the background.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(29 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.callController.callObserver.calls.count == 0) {
            [self logMessage:@"startKeepAliveInterval: no active calls after 29s, stopping keep-alive"];
            [self stopKeepAliveInterval];
        }
    });
}

- (void) stopKeepAliveInterval;
{
    if (keepAlive) {
        [self logMessage:@"stopKeepAliveInterval"];
        [keepAlive invalidate];
        keepAlive = nil;
        // End background task also
        [self _endBackgroundTask];
    }
}

// Sets if the app should keep the JS alive in the background
- (void) keepAliveInBackground:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"keepAliveInBackground"];
    keepAliveInBackground = YES;
    double argVal = [[command.arguments objectAtIndex:0] doubleValue];
    if (argVal > 0) {
        keepAliveInterval = argVal;
    }
}

// Method that gets called if the app is put into the background, will keep JS alive if set
- (void) _keepAliveInBackground;
{
    [self logMessage:@"_keepAliveInBackground"];
    if (keepAliveInBackground) {
        [self startKeepAliveInterval:keepAliveInterval];
    }
}

- (void) stopKeepAliveInBackground:(CDVInvokedUrlCommand*)command
{
    [self logMessage:@"stopKeepAliveInBackground"];
    keepAliveInBackground = NO;
    [self stopKeepAliveInterval];
}

- (void)_endBackgroundTask;
{
  if (bgTask != UIBackgroundTaskInvalid) {
    [self logMessage:@"Ending Background Task"];
    UIApplication *app = [UIApplication sharedApplication];
    [app endBackgroundTask:bgTask];
    bgTask = UIBackgroundTaskInvalid;
  }
  // Stop keepAlive just in case we don't call it from JS
  [self stopKeepAlive:nil];
}

- (void)wsConnect:(CDVInvokedUrlCommand*)command;
{
    NSDictionary* wsOptions = [command argumentAtIndex:0];
    WebSocketAdvanced* ws = [[WebSocketAdvanced alloc] initWithOptions:wsOptions
                                                       commandDelegate:self.commandDelegate
                                                       callbackId:command.callbackId];
    [webSockets setObject:ws forKey:ws.webSocketId];
}

- (void)wsAddListeners:(CDVInvokedUrlCommand*)command;
{
    NSString* webSocketId = [command argumentAtIndex:0];
    BOOL flushRecvBuffer = [command argumentAtIndex:1];
    WebSocketAdvanced* ws = [webSockets valueForKey:webSocketId];
    if (ws != nil) {
        [ws wsAddListeners:command.callbackId flushRecvBuffer:flushRecvBuffer];
    }
}

- (void)wsSend:(CDVInvokedUrlCommand*)command;
{
    NSString* webSocketId = [command argumentAtIndex:0];
    NSString* message = [command argumentAtIndex:1];
    WebSocketAdvanced* ws = [webSockets valueForKey:webSocketId];
    if (ws != nil) {
        [ws wsSendMessage:message];
    }
}

- (void)wsClose:(CDVInvokedUrlCommand*)command;
{
    NSString* webSocketId = [command argumentAtIndex:0];
    NSNumber* code = [command argumentAtIndex:1];
    NSString* reason = [command argumentAtIndex:2];
    WebSocketAdvanced* ws = [webSockets valueForKey:webSocketId];
    if (ws != nil) {
        [ws wsClose:code.integerValue reason:reason];
    }
}

- (void)resetBridgeCallbacks
{
    for (NSMutableArray *callbacks in callbackIds.allValues) {
        [callbacks removeAllObjects];
    }
    self.logCallbackId = nil;
    self.VoIPPushCallbackId = nil;
}

- (void)closeBridgeSockets
{
    for (WebSocketAdvanced *socket in webSockets.allValues) {
        [socket wsClose];
    }
    [webSockets removeAllObjects];
}

// PushKit
- (void)init:(CDVInvokedUrlCommand*)command
{
    self.VoIPPushCallbackId = command.callbackId;
    [self logMessage:[NSString stringWithFormat:@"callbackId: %@", self.VoIPPushCallbackId]];

    [self sendTokenPluginResult];
    NSDictionary<NSString *, NSDictionary *> *notifications = [self.pendingPushNotifications copy];
    [self.pendingPushNotifications removeAllObjects];
    for (NSString *sessionId in notifications) {
        if (self.activeCalls[sessionId] && ![self.endedSessionIds containsObject:sessionId]) {
            [self sendVoIPPushNotification:notifications[sessionId]];
        }
    }
}

- (void)sendVoIPPushNotification:(NSDictionary *)notification
{
    CDVPluginResult *result = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:notification];
    [result setKeepCallbackAsBool:YES];
    [self.commandDelegate sendPluginResult:result callbackId:self.VoIPPushCallbackId];
}

- (void)sendTokenPluginResult {
    if (!self.VoIPPushCallbackId || !self.VoIPPushToken) {
        return;
    }

    NSMutableDictionary* results = [NSMutableDictionary dictionaryWithCapacity:2];
    [results setObject:self.VoIPPushToken forKey:@"deviceToken"];
    [results setObject:@"true" forKey:@"registration"];

    CDVPluginResult* pluginResult = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsDictionary:results];
    [pluginResult setKeepCallbackAsBool:YES];
    [self.commandDelegate sendPluginResult:pluginResult callbackId:self.VoIPPushCallbackId];
}

#pragma mark PushKit Delegate Methods
- (void)pushRegistry:(PKPushRegistry *)registry didUpdatePushCredentials:(PKPushCredentials *)credentials forType:(PKPushType)type{
    if([credentials.token length] == 0) {
        [self logMessage:@"No device token!"];
        return;
    }

    //http://stackoverflow.com/a/9372848/534755
    [self logMessage:[NSString stringWithFormat:@"Device token: %@", credentials.token]];
    const unsigned *tokenBytes = [credentials.token bytes];
    self.VoIPPushToken = [NSString stringWithFormat:@"%08x%08x%08x%08x%08x%08x%08x%08x",
                         ntohl(tokenBytes[0]), ntohl(tokenBytes[1]), ntohl(tokenBytes[2]),
                         ntohl(tokenBytes[3]), ntohl(tokenBytes[4]), ntohl(tokenBytes[5]),
                         ntohl(tokenBytes[6]), ntohl(tokenBytes[7])];

    // Store VoIPPushToken in UserDefaults
    [[NSUserDefaults standardUserDefaults] setObject:self.VoIPPushToken forKey:KEY_VOIP_PUSH_TOKEN];

    [self sendTokenPluginResult];
}
- (void)pushRegistry:(PKPushRegistry *)registry didReceiveIncomingPushWithPayload:(PKPushPayload *)payload forType:(PKPushType)type withCompletionHandler:(void (^)(void))completion
{
    [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: %@", payload]];
    // apsDict and apsMessage seems to be unused
    id apsValue = payload.dictionaryPayload[@"aps"];
    NSDictionary *apsDict = [apsValue isKindOfClass:[NSDictionary class]] ? apsValue : @{};
    id alertValue = apsDict[@"alert"];
    NSString *apsMessage = [alertValue isKindOfClass:[NSString class]] ? alertValue : @"";

    NSDictionary *data = payload.dictionaryPayload[@"data"];
    [self logMessage:[NSString stringWithFormat:@"received data: %@", data]];

    // guard against empty, nil, or non-dictionary data payload
    if (!data || ![data isKindOfClass:[NSDictionary class]] || data.count == 0) {
        [self logMessage:@"didReceiveIncomingPush: data is missing, empty, or not a dictionary; reporting dummy call"];
        [self _reportAndEndDummyCallWithCompletion:completion];
        return;
    }

    NSString *payloadString = data[@"payload"];
    if (![payloadString isKindOfClass:[NSString class]] || payloadString.length == 0) {
        [self logMessage:@"didReceiveIncomingPush: payload is missing, empty, or not a string; reporting dummy call"];
        [self _reportAndEndDummyCallWithCompletion:completion];
        return;
    }

    NSError *error = nil;
    NSData *payloadJsonData = [payloadString dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *payloadObj = [NSJSONSerialization JSONObjectWithData:payloadJsonData options:0 error:&error];
    if (error || ![payloadObj isKindOfClass:[NSDictionary class]]) {
        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: payload is not a valid JSON object; reporting dummy call; error=%@", error]];
        [self _reportAndEndDummyCallWithCompletion:completion];
        return;
    }
    // session_id param is the parsed call_uuid for NS PBX calls, it's session_id = callId + ftag, where call_uuid = callId;ftag;ttag
    id sessionIdValue = [payloadObj valueForKey:@"session_id"] ?: [payloadObj valueForKey:@"call_uuid"];
    NSString *sessionId = [sessionIdValue isKindOfClass:[NSString class]] ? sessionIdValue : nil;
    if (!sessionId || sessionId.length == 0) {
        [self logMessage:@"didReceiveIncomingPush: no session_id or call_uuid (deprecated) in payload, discarding as dummy call"];
        [self _reportAndEndDummyCallWithCompletion:completion];
        return;
    }
    if ([self.endedSessionIds containsObject:sessionId]) {
        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: sessionId %@ already ended, discarding as dummy call", sessionId]];
        [self _reportAndEndDummyCallWithCompletion:completion];
        return;
    }
    id fromValue = [payloadObj valueForKey:@"from"];
    NSString *from = [fromValue isKindOfClass:[NSString class]] && [fromValue length] > 0 ? fromValue : nil;
    id cidValue = [payloadObj valueForKey:@"cid"];
    NSString *callId = nil;
    if ([cidValue isKindOfClass:[NSString class]]) {
        NSString *sanitizedCallId = [[cidValue componentsSeparatedByCharactersInSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]] componentsJoinedByString:@""];
        callId = sanitizedCallId.length > 0 ? sanitizedCallId : nil;
    }
    // Store URL and Call Id so they can be used for call Answer/Reject
    callBackUrl = [payloadObj valueForKey:@"callback_url"];
    NSString *callData = [payloadString copy];
    CXCall *observedCall = [self callForSessionId:sessionId];
    BOOL reportInFlight = [self.activeCalls[sessionId][@"reportInFlight"] boolValue];
    BOOL reportSucceeded = [self.activeCalls[sessionId][@"reportSucceeded"] boolValue];
    if (observedCall || reportInFlight || reportSucceeded) {
        // Already known to CallKit (e.g. answered with answerCall before this push): keep that call. PushKit still
        // requires reporting an incoming call; reporting the existing UUID fails with CallUUIDAlreadyExists.
        NSUUID *callUUID = self.activeCalls[sessionId][@"callUUID"];
        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: keeping existing call and re-reporting same UUID; sessionId=%@ callUUID=%@ observed=%d connected=%d reportInFlight=%d reportSucceeded=%d",
            sessionId, callUUID, observedCall != nil, observedCall.hasConnected, reportInFlight, reportSucceeded]];
        if (!self.activeCalls[sessionId][@"callData"]) {
            self.activeCalls[sessionId][@"callData"] = callData;
        }
        CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
        callUpdate.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:callId ?: from ?: @"Unknown"];
        callUpdate.localizedCallerName = from;
        [self.provider reportNewIncomingCallWithUUID:callUUID update:callUpdate completion:^(NSError * _Nullable error) {
            if (error != nil) {
                [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: CallKit rejected re-report; keeping existing call; sessionId=%@ callUUID=%@ error=%@", sessionId, callUUID, error]];
            } else {
                [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: CallKit accepted re-report; sessionId=%@ callUUID=%@", sessionId, callUUID]];
            }
            completion();
        }];
    } else {
        hasVideo = ![@"incoming_phone_call" isEqual:payloadObj[@"type"]];
        self.activeCalls[sessionId] = [self newActiveCallEntryWithUUID:[[NSUUID alloc] init]];
        self.activeCalls[sessionId][@"callData"] = callData;

        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: starting new incoming call; sessionId=%@ callUUID=%@", sessionId, self.activeCalls[sessionId][@"callUUID"]]];
        [self _reportIncomingCallForSessionId:sessionId callName:from callId:callId ?: from ?: @"Unknown"
                                   completion:^(NSError * _Nullable reportError, BOOL dismissed) {
            completion();
        }];
    }

    NSDictionary *notification = @{@"function": apsMessage, @"extra": callData};
    if (self.VoIPPushCallbackId.length && self.commandDelegate) {
        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: sending push payload to JavaScript; sessionId=%@", sessionId]];
        [self sendVoIPPushNotification:notification];
    } else if (self.activeCalls[sessionId]) {
        [self logMessage:[NSString stringWithFormat:@"didReceiveIncomingPush: queuing push payload until a JavaScript listener registers; sessionId=%@", sessionId]];
        self.pendingPushNotifications[sessionId] = notification;
    }
}

// Handles all remote push notifications sent from forked FCM, only action on a dismiss notification
- (void)handleRemotePushNotification:(NSNotification *)notification {
    NSDictionary *userInfo = notification.object;
    [self logMessage:[NSString stringWithFormat:@"Received remote notification: %@", userInfo]];

    // Checks if payload param is in notification
    NSString *payloadString = userInfo[@"payload"];
    if (![payloadString isKindOfClass:[NSString class]] || payloadString.length == 0) {
        [self logMessage:@"No valid payload string found in notification"];
        return;
    }

    NSData *payloadData = [payloadString dataUsingEncoding:NSUTF8StringEncoding];
    NSError *error = nil;

    // Parse JSON payload
    NSDictionary *payloadDict = [NSJSONSerialization JSONObjectWithData:payloadData options:0 error:&error];
    if (error || ![payloadDict isKindOfClass:[NSDictionary class]]) {
        [self logMessage:[NSString stringWithFormat:@"Error parsing payload JSON: %@", error]];
        return;
    }

    // Do something if dismiss key is present and true
    if (payloadDict[@"dismiss"] == nil || payloadDict[@"dismiss"] == [NSNull null] || ![payloadDict[@"dismiss"] boolValue]) {
        [self logMessage:@"Dismiss key not found in payload or is false"];
        return;
    } else {
        [self _dismissRingingCall:payloadDict[@"session_id"]];
    }
}

- (void)logMessage:(NSString *)message
{
    NSLog(@"[CordovaCall]: %@", message);

    NSString *line = [message copy] ?: @"(null)";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.logCallbackId && self.commandDelegate) {
            [self sendLogMessage:line];
            return;
        }
        if (!self.pendingLogMessages) {
            self.pendingLogMessages = [NSMutableArray new];
        }
        if (self.pendingLogMessages.count == MAX_PENDING_LOG_MESSAGES) {
            [self.pendingLogMessages removeObjectAtIndex:0];
            self.droppedLogMessageCount++;
        }
        [self.pendingLogMessages addObject:line];
    });
}

- (void)registerLogListener:(CDVInvokedUrlCommand *)command
{
    if (self.logCallbackId) {
        CDVPluginResult *result = [CDVPluginResult resultWithStatus:CDVCommandStatus_ERROR
                                                   messageAsString:@"CallKit log listener is already registered"];
        [self.commandDelegate sendPluginResult:result callbackId:command.callbackId];
        return;
    }

    self.logCallbackId = command.callbackId;
    if (self.droppedLogMessageCount > 0) {
        [self sendLogMessage:[NSString stringWithFormat:@"%lu earlier messages exceeded the JavaScript log buffer; see the native log",
            (unsigned long)self.droppedLogMessageCount]];
        self.droppedLogMessageCount = 0;
    }
    for (NSString *line in self.pendingLogMessages) {
        [self sendLogMessage:line];
    }
    self.pendingLogMessages = nil;
}

- (void)sendLogMessage:(NSString *)line
{
    NSString *prefixedLine = [NSString stringWithFormat:@"[CordovaCall]: %@", line];
    CDVPluginResult *result = [CDVPluginResult resultWithStatus:CDVCommandStatus_OK messageAsString:prefixedLine];
    [result setKeepCallbackAsBool:YES];
    [self.commandDelegate sendPluginResult:result callbackId:self.logCallbackId];
}
@end

void CordovaCallStartNativeService(void)
{
    [CordovaCallCoordinator sharedCoordinator];
}

@interface CordovaCall ()
@property (nonatomic, strong) CordovaCallCoordinator *coordinator;
@end

@implementation CordovaCall

- (void)pluginInitialize
{
    CordovaCallCoordinator *coordinator = [CordovaCallCoordinator sharedCoordinator];
    self.coordinator = coordinator;
    if (coordinator.bridge != self) {
        [coordinator resetBridgeCallbacks];
        [coordinator closeBridgeSockets];
        coordinator.bridge = self;
    }
}

- (void)onReset
{
    CordovaCallCoordinator *coordinator = self.coordinator;
    if (coordinator.bridge == self) {
        [coordinator resetBridgeCallbacks];
    }
    [super onReset];
}

- (void)dispose
{
    CordovaCallCoordinator *coordinator = self.coordinator;
    if (coordinator.bridge == self) {
        [coordinator resetBridgeCallbacks];
        [coordinator closeBridgeSockets];
        coordinator.bridge = nil;
    }
    self.coordinator = nil;
    [super dispose];
}

#define FORWARD_COMMAND(name) \
    - (void)name:(CDVInvokedUrlCommand *)command { \
        [self.coordinator name:command]; \
    }

FORWARD_COMMAND(init)
FORWARD_COMMAND(setupAudioSession)
FORWARD_COMMAND(setAppName)
FORWARD_COMMAND(setIcon)
FORWARD_COMMAND(setRingtone)
FORWARD_COMMAND(setIncludeInRecents)
FORWARD_COMMAND(setDTMFState)
FORWARD_COMMAND(setAllowUnmute)
FORWARD_COMMAND(setVideo)
FORWARD_COMMAND(receiveCall)
FORWARD_COMMAND(answerCall)
FORWARD_COMMAND(sendCall)
FORWARD_COMMAND(connectCall)
FORWARD_COMMAND(updateCallName)
FORWARD_COMMAND(endCall)
FORWARD_COMMAND(registerEvent)
FORWARD_COMMAND(mute)
FORWARD_COMMAND(unmute)
FORWARD_COMMAND(speakerOn)
FORWARD_COMMAND(speakerOff)
FORWARD_COMMAND(getAudioRoute)
FORWARD_COMMAND(callNumber)
FORWARD_COMMAND(hold)
FORWARD_COMMAND(unhold)
FORWARD_COMMAND(group)
FORWARD_COMMAND(dismissRingingCall)
FORWARD_COMMAND(keepAlive)
FORWARD_COMMAND(stopKeepAlive)
FORWARD_COMMAND(keepAliveInBackground)
FORWARD_COMMAND(stopKeepAliveInBackground)
FORWARD_COMMAND(wsConnect)
FORWARD_COMMAND(wsAddListeners)
FORWARD_COMMAND(wsSend)
FORWARD_COMMAND(wsClose)
FORWARD_COMMAND(log)
FORWARD_COMMAND(registerLogListener)

#undef FORWARD_COMMAND

@end
