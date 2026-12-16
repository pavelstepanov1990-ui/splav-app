/// Supabase project for group trips, accounts and cloud routes (West EU, Ireland).
///
/// Fill in from Supabase → Project Settings → API (Project URL and the
/// publishable / anon key). The key is meant to be public: the database only
/// allows the trip functions from supabase/schema.sql.
///
/// Can also be set at build time:
/// flutter run --dart-define=SUPABASE_URL=... --dart-define=SUPABASE_KEY=...
const String kSupabaseUrl =
    String.fromEnvironment('SUPABASE_URL', defaultValue: 'https://hlwkdxmiyiwmimszmsyx.supabase.co');
const String kSupabaseKey =
    String.fromEnvironment('SUPABASE_KEY', defaultValue: 'sb_publishable_4JFMcgU3mweCgP7f1z47Iw_rulrNAVh');
