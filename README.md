# cordova-plugin-callkit
Cordova plugin that enables CallKit + PushKit (iOS) &amp; ConnectionService (Android) functionality to display native UI.

This plugin is basically a merged of 2 plugins, which are, [WebsiteBeaver/CordovaCall](https://github.com/WebsiteBeaver/CordovaCall) and [Hitman666/cordova-ios-voip-push](https://github.com/Hitman666/cordova-ios-voip-push), to basically fulfill iOS 13's requirement for VOIP Push Notification. All credits goes to both of them.

For those who are unaware of iOS 13's requirement for VOIP Push Notification, the change being made here is once your app receives a VOIP Push Notification, it is mandatory to inform the OS that there's a new incoming call, otherwise your app will be forced terminated and banned from getting further VOIP Push Notifications if there's too many failed attempts until the app is reinstalled.

Why the merge is essential? This is essential because in iOS 13, Cordova WebView won't initialize if the app is not started, upon receiving the VOIP Push Notification. It is started only when the incoming call is reported hence, everything must be handled natively.

# Install

Add the plugin to your Cordova project:

`cordova plugin add cordova-plugin-callkit`

# API Guide

For this, just refer to [WebsiteBeaver/CordovaCall](https://github.com/WebsiteBeaver/CordovaCall) and [Hitman666/cordova-ios-voip-push](https://github.com/Hitman666/cordova-ios-voip-push). I'm not gonna be bothered to merge the documentations at all since both of them already provide excellent guides on how to use them. The namespaces in this plugin are identical to both of the repos since this plugin combines both of them into one, like I mentioned above.

# Usage

Once the plugin is installed, the only thing that you need to do is to push a VOIP notification with the following data payload structure:

```javascript
{
  Caller: {
    Username: 'Display Name',
    ConnectionId: 'Unique Call ID'
  }
}
```

If you need more parameters, just add them into the structure to your liking. Basically, the `Username` property is mapped to the name displayed on the call screen and the `ConnectionId` property is mapped to the unique ID for the incoming call (value is optional but property must be provided in the object).

You guys might be wondering, so far it is all about iOS, how about Android? As for Android, no modifications are required for the original plugin since background notifications can handle everything.

On iOS, if the user declines before JavaScript registers a `reject` listener, the event is replayed on registration with the original call payload.

# iOS: cold-start incoming calls

The plugin initializes one native CallKit provider and PushKit registry at application launch, independently of the Cordova WebView. It reports a VoIP push to CallKit before waiting for any JavaScript. When the WebView starts, registering `VoIPPushNotification` replays buffered pushes for calls that are still active. Registering `CordovaCall.on('answer', ...)` replays any queued system UI answer with the original JSON payload, once CallKit has activated audio.

To verify on a physical device, start with the app process not running and send a real VoIP push. The native console should show `Native CallKit and PushKit initialized`, `didReceiveIncomingPush`, and a successful incoming CallKit report without first opening the app. Answer from the system call screen and confirm Facetalk receives the original call payload once.

# iOS: answering outside the CallKit UI

When the user answers from somewhere other than the CallKit UI (e.g. an in-app button or a Live Activity), call
`CordovaCall.answerCall(sessionId, from, id, callData, success, error)` before creating the call's media. It reports
the call to CallKit if needed, then requests a `CXAnswerCallAction`, so CallKit activates the audio session (WebRTC
audio stays disabled until `didActivateAudioSession`). `success` fires once the audio session is active for the
answered call; create media then. Do not wait for WebRTC's `audioSessionDidStartPlayOrRecord`, which only fires once a
peer connection exists. A programmatic answer does not emit the `answer` event.
Once an incoming-call report succeeds, answers reuse its UUID even if CallKit's call observer has not updated yet.
Concurrent incoming-call reports for the same session share one CallKit report and receive its completion result.
If a CallKit UI answer is already awaiting audio activation, `answerCall` waits for it instead of submitting another answer.
This also applies when the UI answer arrives while a programmatic answer transaction is awaiting its result.
Ending a session before it has been reported blocks stale answers and delayed pushes until an explicit new
`receiveCall` or outgoing call reuses that session.
After answer activation, ending the call follows the normal `hangup`/audio-deactivation path even if the observer
still lacks the call or reports it as unconnected.
If overlapping end requests occur, one rejected request does not allow answers while another end request or
queued hangup remains pending.
Delayed VoIP pushes for ended sessions are discarded without ringing or forwarding their stale payload to JavaScript.
They report and immediately end a dummy call to satisfy PushKit's incoming-call reporting requirement.

# iOS: logging

On iOS the plugin logs to `NSLog` immediately and automatically registers a persistent Cordova
callback on `deviceready` to forward the same messages to the app's `console.debug` with the
`[CordovaCall]:` prefix. It replays up to 500 buffered messages in order before forwarding live
messages, including after a WebView reload.
If the buffer fills, the console reports how many earlier messages remain only in the native log.
For incoming calls, follow `sessionId` across PushKit receipt, CallKit registration, the answer action,
audio readiness, and JavaScript callback delivery. CallKit logs also include the call or action UUID
where available. A report or transaction being accepted does not mean answer audio is ready yet.
Messages are not redacted and can contain push tokens and notification data. Do not send this console
output to remote collectors or route it back into `CordovaCall.log`.

# Lifecycle regression tests

On macOS with Xcode command-line tools, run `python3 tests/test_ios_call_lifecycle.py -v`.
The tests compile the plugin's lifecycle methods against deterministic CallKit/PushKit doubles using Foundation.
They invoke the answer handler with audio active and inactive, checking callback timing and programmatic-event suppression.
They do not replace device testing of CallKit audio activation and push delivery.

# Conclusion

I hope that this plugin will help other people out there who is struggling to figure this portion out. Again, I wanted to thank the original creators of these plugins. Without them, I couldn't figure out on how to do all this. If there's any questions, feel free to contact me. I'll try my best to help.
