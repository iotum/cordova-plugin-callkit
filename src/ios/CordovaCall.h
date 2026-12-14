#import <Cordova/Cordova.h>

FOUNDATION_EXPORT void CordovaCallStartNativeService(void);

@protocol CordovaCallCommands
- (void)init:(CDVInvokedUrlCommand*)command;
- (void)setupAudioSession:(CDVInvokedUrlCommand*)command;

- (void)setAppName:(CDVInvokedUrlCommand*)command;
- (void)setIcon:(CDVInvokedUrlCommand*)command;
- (void)setRingtone:(CDVInvokedUrlCommand*)command;
- (void)setIncludeInRecents:(CDVInvokedUrlCommand*)command;
- (void)setDTMFState:(CDVInvokedUrlCommand*)command;
- (void)setAllowUnmute:(CDVInvokedUrlCommand*)command;
- (void)setVideo:(CDVInvokedUrlCommand*)command;

- (void)receiveCall:(CDVInvokedUrlCommand*)command;
- (void)answerCall:(CDVInvokedUrlCommand*)command;
- (void)sendCall:(CDVInvokedUrlCommand*)command;
- (void)connectCall:(CDVInvokedUrlCommand*)command;
- (void)updateCallName:(CDVInvokedUrlCommand*)command;
- (void)endCall:(CDVInvokedUrlCommand*)command;
- (void)registerEvent:(CDVInvokedUrlCommand*)command;
- (void)mute:(CDVInvokedUrlCommand*)command;
- (void)unmute:(CDVInvokedUrlCommand*)command;
- (void)speakerOn:(CDVInvokedUrlCommand*)command;
- (void)speakerOff:(CDVInvokedUrlCommand*)command;
- (void)getAudioRoute:(CDVInvokedUrlCommand*)command;
- (void)callNumber:(CDVInvokedUrlCommand*)command;
- (void)hold:(CDVInvokedUrlCommand*)command;
- (void)unhold:(CDVInvokedUrlCommand*)command;
- (void)group:(CDVInvokedUrlCommand*)command;
- (void)dismissRingingCall:(CDVInvokedUrlCommand*)command;
- (void)keepAlive:(CDVInvokedUrlCommand*)command;
- (void)stopKeepAlive:(CDVInvokedUrlCommand*)command;
- (void)keepAliveInBackground:(CDVInvokedUrlCommand*)command;
- (void)stopKeepAliveInBackground:(CDVInvokedUrlCommand*)command;
- (void)wsConnect:(CDVInvokedUrlCommand*)command;
- (void)wsAddListeners:(CDVInvokedUrlCommand*)command;
- (void)wsSend:(CDVInvokedUrlCommand*)command;
- (void)wsClose:(CDVInvokedUrlCommand*)command;
- (void)log:(CDVInvokedUrlCommand*)command;
- (void)registerLogListener:(CDVInvokedUrlCommand *)command;
@end

@interface CordovaCall : CDVPlugin <CordovaCallCommands>
@end
