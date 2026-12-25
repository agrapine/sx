# vendors/fcm — FCM through Google Play services

An Android app's Firebase Cloud Messaging token and pushes, with no Firebase
SDK in the APK: the module speaks to Google Play services directly. The
token is an ordinary FCM registration token, so a server sends to it through
FCM's HTTP v1 API (`std/pushes.sx`'s `Fcm`).

```sx
fcm :: @import "vendors/fcm/fcm.sx";

plat := mem.make(context.allocator, AndroidPlatform{
    pushRegistrar = fcm.registrar(.{ id = …, number = …, appId = …, apiKey = … }),
});
plat.registerForPush();   // the batch carries .pushToken / .pushTokenFailed
```

The project values are the app's `google-services.json`'s:
`project_info.project_id`, `project_info.project_number`, the client's
`client_info.mobilesdk_app_id` and its `api_key[0].current_key`.

The import claims the `INTERNET` permission, the `POST_NOTIFICATIONS`
permission a push's notification shows under, and the receiver pushes arrive
through (`@BuildOptions.addAndroidPermission`, `addAndroidReceiver`). The
platform never imports the module: `AndroidPlatform.pushRegistrar` is the
seam.

## Protocol

1. **Installation.** Each request to the installation service carries
   `x-goog-api-key`, `X-Android-Package` and `X-Android-Cert`, the upper-case
   hex SHA-1 of the app's signing certificate, by which an API key held to
   Android apps admits it.
   `POST https://firebaseinstallations.googleapis.com/v1/projects/{id}/installations`
   with `{"fid","appId","authVersion":"FIS_v2"}` answers the FID, a refresh
   token and an auth token. A FID is 17 random bytes whose first byte's high
   nibble is `0111`, in base64url cut to 22 characters. The app keeps the FID
   and refresh token in `no_backup/sx-fcm.json`; a later launch asks
   `…/installations/{fid}/authTokens:generate` under
   `Authorization: FIS_v2 <refresh token>`, and an installation that answers
   401 or 404 is replaced.
2. **Token.** `bindService` to Play services' `com.google.android.c2dm.intent.REGISTER`
   service, then a `Message` with `what = 1`, `replyTo` the app's `Messenger`
   and data `{"pkg", "data": extras}`. The extras: `scope` `*`, `sender` and
   `subtype` the project number, `gmp_app_id`, `appid` the FID, and
   `Goog-Firebase-Installations-Auth` the auth token. The reply's data holds
   `{"data": {"registration_id"}}` or `{"data": {"error"}}`; an `RST` or
   `INSTANCE_ID_RESET` error replaces the installation once.
3. **Pushes.** Play services sends an ordered `com.google.android.c2dm.intent.RECEIVE`
   broadcast, which only a holder of `com.google.android.c2dm.permission.SEND`
   may send. A notification push carries `gcm.notification.title`,
   `gcm.notification.body` and `gcm.notification.tag`; the receiver shows it
   under the platform's channel, tagged with its tag or else its
   `google.message_id`, and answers `RESULT_OK`. Its tap gives the app
   `.notificationTapped` with the message's `data`: the extras that hold a
   string and are not FCM's own (`google.…`, `gcm.…`, `from`, `message_type`,
   `collapse_key`). A data-only push shows nothing.

The client half of steps 1 and 2 is Firebase's open-source
`firebase-messaging` (`GmsRpc`) and `firebase-installations`
(`FirebaseInstallationServiceClient`); the Play services half of step 2 is
microG's `PushRegisterService`.

## Verified

| Android | Google Play services | Token | Same token on relaunch | Push to a stopped process shows |
| --- | --- | --- | --- | --- |
| 9 (API 28) | 21.45.15 | yes | yes | yes |
| 17 (API 37) | 26.29.32 | yes | yes | yes |
