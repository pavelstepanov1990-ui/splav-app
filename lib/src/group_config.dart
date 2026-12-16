/// Supabase project for group trips.
///
/// Fill in from Supabase → Project Settings → API (Project URL and the
/// publishable / anon key). The key is meant to be public: the database only
/// allows the trip functions from supabase/schema.sql.
///
/// Can also be set at build time:
/// flutter run --dart-define=SUPABASE_URL=... --dart-define=SUPABASE_KEY=...
const String kSupabaseUrl = String.fromEnvironment('SUPABASE_URL', defaultValue: '');
const String kSupabaseKey = String.fromEnvironment('SUPABASE_KEY', defaultValue: '');
