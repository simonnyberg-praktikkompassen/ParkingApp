-- Edge Function garage-sync läser den delade nyckeln ur Vault (slipper secret i två ställen).
-- Nyckeln skapas slumpmässigt här och syns aldrig i git eller chatt.
create or replace function park_garage_sync_secret() returns text
language sql stable security definer set search_path = public, extensions as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'garage_sync_secret'
$$;
revoke all on function park_garage_sync_secret() from public, anon, authenticated;
grant execute on function park_garage_sync_secret() to service_role;

select vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'garage_sync_secret', 'Garage-synk nyckel')
 where not exists (select 1 from vault.secrets where name = 'garage_sync_secret');
select vault.create_secret('https://sntuuntgoyagccpvtpvf.supabase.co/functions/v1/garage-sync', 'garage_sync_url', 'Garage-synk URL')
 where not exists (select 1 from vault.secrets where name = 'garage_sync_url');
