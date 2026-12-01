-- TidyPepple – Kontingente beim Umschlüsseln und Ersetzen, Rotation nur mit Nachweis.
--
-- 1. `reencrypt_records` (0007) prüfte das Kontingent für Aufgaben nicht. Nach jeder Rotation
--    ließ sich so jeder Record auf 1 MiB aufblasen – ein Vault mit 50 MiB Kontingent hielt
--    danach ein Vielfaches davon. Echtes Umschlüsseln vergrößert nichts (gleiche Länge von IV
--    und Ciphertext), die Prüfung trifft also nur, wer Daten hineinschmuggelt.
--
-- 2. Die Policy "Anhaenge ersetzen" (0007) hatte keine Prüfung des Kontingents. Viele winzige
--    Dateien hochladen und jede durch eine 5-MiB-Datei ersetzen umging es beliebig weit. Jetzt
--    gilt beim Ersetzen dieselbe Grenze wie beim Hochladen, nur ohne die Datei, die gerade
--    ersetzt wird: Ein Vault knapp am Kontingent muss bei der Rotation seine Anhänge noch
--    neu verschlüsseln können.
--
-- 3. Rotieren ging ohne Nachweis, solange ein Vault noch keinen `key_check` hatte (Vaults von
--    vor 0007, deren Geräte seither nicht mit Passphrase entsperrt wurden). Eine erbeutete
--    Sitzung konnte damit einen unbrauchbaren Schlüsselbund einspielen, alle Tokens löschen
--    und jedes Gerät vom Push aussperren. Jetzt:
--      - `rotate_vault_key` verlangt einen hinterlegten Nachweis.
--      - `register_key_check` darf nur der Eigentümer.
--      - Die App fragt auf Geräten eines solchen Vaults einmal nach der Passphrase und trägt
--        den Nachweis dabei nach (SyncProvider).
--    Was bleibt: Wer eine Sitzung erbeutet, bevor ein Gerät des Eigentümers den Nachweis
--    nachgetragen hat, kann selbst einen eintragen und danach rotieren. Prüfen kann der Server
--    einen ersten Nachweis nicht, er kennt den Schlüssel nicht.

-- ---------------------------------------------------------------------------
-- 1. Kontingent beim Umschlüsseln
-- ---------------------------------------------------------------------------

-- Unverändert gegenüber 0007 bis auf die Prüfung des Kontingents am Ende, wie in `write_records`.
create or replace function public.reencrypt_records(p_vault_id uuid, p_records jsonb)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_version int;
  v_count   int;
  v_before  bigint;
  v_after   bigint;
  v_quota   bigint;
begin
  if auth.uid() is null or not private.is_vault_member(p_vault_id) then
    raise exception 'Kein Zugriff auf diesen Vault.' using errcode = 'TP002';
  end if;
  if not private.has_active_sync(auth.uid()) then
    raise exception 'Synchronisation erfordert ein aktives Abo.' using errcode = 'TP001';
  end if;

  -- Dieselbe Sperre wie `write_records`: kein Push schiebt sich dazwischen.
  perform pg_advisory_xact_lock(hashtextextended('push_records:' || p_vault_id::text, 0));

  select coalesce((v.keyring->>'keyVersion')::int, 1) into v_version from public.vaults v where v.id = p_vault_id;
  select coalesce((select u.record_bytes from private.vault_usage u where u.vault_id = p_vault_id), 0)
    into v_before;

  update public.records r
  set iv = x->>'iv', ct = x->>'ct', key_version = (x->>'keyVersion')::int
  from jsonb_array_elements(p_records) as x
  where r.vault_id = p_vault_id
    and r.id = (x->>'id')::uuid
    and r.hlc = x->>'hlc'
    and (x->>'keyVersion')::int = v_version
    and r.key_version < v_version;
  get diagnostics v_count = row_count;

  select coalesce((select u.record_bytes from private.vault_usage u where u.vault_id = p_vault_id), 0)
    into v_after;
  select s.record_quota_bytes into v_quota from private.settings s;
  -- Bricht das ganze Umschlüsseln ab. Wie bei `write_records` nur, wenn es den Platz vergrößert.
  if v_after > v_quota and v_after > v_before then
    raise exception 'Der Speicher für Aufgaben ist voll.' using errcode = 'TP006';
  end if;

  return v_count;
end;
$$;

revoke execute on function public.reencrypt_records(uuid, jsonb) from public, anon;
grant execute on function public.reencrypt_records(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Kontingent beim Ersetzen von Anhängen
-- ---------------------------------------------------------------------------

-- Belegter Platz eines Vaults ohne das Objekt `p_name`. Wie `vault_attachment_bytes` im
-- Schema `private`, sonst ließe sich der Platz fremder Vaults abfragen.
create or replace function private.vault_attachment_bytes_except(p_vault_id uuid, p_name text)
returns bigint
language sql
stable
security definer
set search_path = public, storage
as $$
  select coalesce(sum((o.metadata->>'size')::bigint), 0)
  from storage.objects o
  where o.bucket_id = 'attachments'
    and public.attachment_vault(o.name) = p_vault_id
    and o.name is distinct from p_name;
$$;

revoke execute on function private.vault_attachment_bytes_except(uuid, text) from public, anon;
grant execute on function private.vault_attachment_bytes_except(uuid, text) to authenticated;

drop policy if exists "Anhaenge ersetzen" on storage.objects;

create policy "Anhaenge ersetzen" on storage.objects
  for update to authenticated
  using (bucket_id = 'attachments' and private.is_vault_member(public.attachment_vault(name)))
  with check (
    bucket_id = 'attachments'
    and private.is_vault_member(public.attachment_vault(name))
    and private.has_active_sync(auth.uid())
    and private.vault_attachment_bytes_except(public.attachment_vault(name), name) < public.attachment_quota_bytes()
  );

-- ---------------------------------------------------------------------------
-- 3. Rotation nur mit hinterlegtem Nachweis
-- ---------------------------------------------------------------------------

-- Unverändert gegenüber 0007 bis auf: nur der Eigentümer.
create or replace function public.register_key_check(p_vault_id uuid, p_key_version int, p_proof text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.vaults v where v.id = p_vault_id and v.owner_id = auth.uid()
  ) then
    raise exception 'Kein Zugriff auf diesen Vault.' using errcode = 'TP002';
  end if;

  update public.vaults v
  set key_check = private.key_check_hash(p_proof)
  where v.id = p_vault_id
    and v.key_check is null
    and coalesce((v.keyring->>'keyVersion')::int, 1) = p_key_version;
  return found;
end;
$$;

revoke execute on function public.register_key_check(uuid, int, text) from public, anon;
grant execute on function public.register_key_check(uuid, int, text) to authenticated;

-- Unverändert gegenüber 0007 bis auf: ohne hinterlegten Nachweis keine Rotation.
create or replace function public.rotate_vault_key(
  p_vault_id  uuid,
  p_proof     text,
  p_keyring   jsonb,
  p_new_proof text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_vault public.vaults%rowtype;
  v_old_version int;
begin
  if auth.uid() is null then
    raise exception 'Nicht angemeldet.' using errcode = 'TP002';
  end if;

  select * into v_vault from public.vaults v
  where v.id = p_vault_id and v.owner_id = auth.uid()
  for update;
  if not found then
    raise exception 'Kein Zugriff auf diesen Vault.' using errcode = 'TP002';
  end if;

  -- Rotieren schreibt den ganzen Bestand neu, das gehört zum Sync.
  if not private.has_active_sync(auth.uid()) then
    raise exception 'Synchronisation erfordert ein aktives Abo.' using errcode = 'TP001';
  end if;

  -- Ohne hinterlegten Nachweis ließe sich nicht unterscheiden, ob hier der Schlüssel oder nur
  -- eine erbeutete Sitzung spricht. Die App trägt ihn beim Entsperren mit Passphrase nach.
  if v_vault.key_check is null or v_vault.key_check <> private.key_check_hash(p_proof) then
    raise exception 'Der bisherige Schlüssel stimmt nicht.' using errcode = 'TP008';
  end if;

  v_old_version := coalesce((v_vault.keyring->>'keyVersion')::int, 1);
  if p_keyring is null
    or (p_keyring->>'keyVersion')::int is distinct from v_old_version + 1
    or p_keyring->'vaultId' is distinct from v_vault.keyring->'vaultId'
    or p_keyring->'identityPublicKey' is distinct from v_vault.keyring->'identityPublicKey'
    or jsonb_typeof(p_keyring->'passphrase') is distinct from 'object'
    or jsonb_typeof(p_keyring->'recovery') is distinct from 'object'
    or jsonb_typeof(p_keyring->'previousKeys') is distinct from 'array'
  then
    -- Häufigster Grund: ein anderes Gerät hat gerade selbst rotiert.
    raise exception 'Der Schlüsselbund passt nicht zum aktuellen Stand.' using errcode = '22023';
  end if;

  update public.vaults
  set keyring = p_keyring, key_check = private.key_check_hash(p_new_proof)
  where id = p_vault_id;

  -- Jedes Token verpackt den alten Schlüssel; mit ihm käme es weiter an alles Neue.
  delete from public.api_tokens t where t.vault_id = p_vault_id;
end;
$$;

revoke execute on function public.rotate_vault_key(uuid, text, jsonb, text) from public, anon;
grant execute on function public.rotate_vault_key(uuid, text, jsonb, text) to authenticated;
