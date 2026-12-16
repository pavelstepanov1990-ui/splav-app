/// Settings for signing in with Google.
///
/// From Google Cloud Console → APIs & Services → Credentials (see
/// docs/registration.md). Empty means the Google button is hidden.
///
/// Can also be set at build time:
/// flutter run --dart-define=GOOGLE_WEB_CLIENT_ID=... --dart-define=GOOGLE_IOS_CLIENT_ID=...
const String kGoogleWebClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID', defaultValue: '');
const String kGoogleIosClientId = String.fromEnvironment('GOOGLE_IOS_CLIENT_ID', defaultValue: '');
