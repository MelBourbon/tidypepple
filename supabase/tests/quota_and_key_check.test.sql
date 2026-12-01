-- Prüft 0008_quota_and_key_check.sql: Kontingent beim Umschlüsseln und beim Ersetzen von
-- Anhängen, Rotation nur mit hinterlegtem Nachweis.

\set ON_ERROR_STOP on

insert into auth.users (id, email, email_confirmed_at) values
  ('a8000000-0000-4000-8000-000000000001', 'quote@example.com', now()),
  ('a8000000-0000-4000-8000-000000000009', 'mitglied@example.com', now());

insert into public.vaults (id, owner_id, keyring) values (
  'a8000000-0000-4000-8000-000000000002',
  'a8000000-0000-4000-8000-000000000001',
  '{"vaultId": "a8000000-0000-4000-8000-000000000002", "keyVersion": 1,
    "passphrase": {"wrapped": "p1"}, "recovery": {"wrapped": "r1"},
    "identityPublicKey": "pub", "identityPrivateKey": {"ct": "priv1"}}'::jsonb
);
-- Ein zweites Mitglied, das nicht Eigentümer ist (geteilte Vaults).
insert into public.vault_members (vault_id, user_id) values
  ('a8000000-0000-4000-8000-000000000002', 'a8000000-0000-4000-8000-000000000001'),
  ('a8000000-0000-4000-8000-000000000002', 'a8000000-0000-4000-8000-000000000009');
insert into public.subscriptions (user_id, provider_sub_id, status, current_period_end) values
  ('a8000000-0000-4000-8000-000000000001', 'sub_q1', 'active', now() + interval '30 days'),
  ('a8000000-0000-4000-8000-000000000009', 'sub_q9', 'active', now() + interval '30 days');

-- Kleines Kontingent, damit der Test mit wenigen Bytes auskommt.
update private.settings set record_quota_bytes = 2000;

-- Ohne hinterlegten Nachweis keine Rotation, und eintragen darf ihn nur der Eigentümer.
do $$
declare
  vault uuid := 'a8000000-0000-4000-8000-000000000002';
  v2    jsonb := '{"vaultId": "a8000000-0000-4000-8000-000000000002", "keyVersion": 2,
                  "passphrase": {"wrapped": "p2"}, "recovery": {"wrapped": "r2"},
                  "identityPublicKey": "pub", "identityPrivateKey": {"ct": "priv2"},
                  "previousKeys": []}'::jsonb;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', 'a8000000-0000-4000-8000-000000000001')::text, true);
  set local role authenticated;
  begin
    perform public.rotate_vault_key(vault, 'beliebig', v2, 'neu');
    raise exception 'Ohne hinterlegten Nachweis haette die Rotation scheitern muessen';
  exception when sqlstate 'TP008' then null;
  end;

  perform set_config('request.jwt.claims', json_build_object('sub', 'a8000000-0000-4000-8000-000000000009')::text, true);
  begin
    perform public.register_key_check(vault, 1, 'vom-mitglied');
    raise exception 'Nur der Eigentuemer darf den Nachweis eintragen';
  exception when sqlstate 'TP002' then null;
  end;

  perform set_config('request.jwt.claims', json_build_object('sub', 'a8000000-0000-4000-8000-000000000001')::text, true);
  assert public.register_key_check(vault, 1, 'beweis-v1'), 'Der Eigentuemer muss den Nachweis eintragen koennen';
  reset role;

  assert (select v.keyring->>'keyVersion' from public.vaults v where v.id = vault) = '1',
    'Die gescheiterte Rotation darf nichts geaendert haben';
  raise notice 'Rotation ohne Nachweis, Nachweis nur vom Eigentuemer - bestanden';
end $$;

-- Umschlüsseln darf den Platz nicht über das Kontingent hinaus vergrößern.
do $$
declare
  vault uuid := 'a8000000-0000-4000-8000-000000000002';
  rec1  uuid := 'a8000000-0000-4000-8000-000000000011';
  rec2  uuid := 'a8000000-0000-4000-8000-000000000012';
  v2    jsonb := '{"vaultId": "a8000000-0000-4000-8000-000000000002", "keyVersion": 2,
                  "passphrase": {"wrapped": "p2"}, "recovery": {"wrapped": "r2"},
                  "identityPublicKey": "pub", "identityPrivateKey": {"ct": "priv2"},
                  "previousKeys": [{"keyVersion": 1, "wrapped": {}}]}'::jsonb;
  n     int;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', 'a8000000-0000-4000-8000-000000000001')::text, true);
  set local role authenticated;

  perform public.push_records(vault, jsonb_build_array(
    jsonb_build_object('id', rec1, 'hlc', '000000000000010:0000:aaaa', 'iv', 'iv', 'ct', repeat('a', 100), 'keyVersion', 1),
    jsonb_build_object('id', rec2, 'hlc', '000000000000010:0000:aaaa', 'iv', 'iv', 'ct', repeat('b', 100), 'keyVersion', 1)));
  perform public.rotate_vault_key(vault, 'beweis-v1', v2, 'beweis-v2');

  -- Aufgeblasen: scheitert ganz, nichts ist ersetzt.
  begin
    perform public.reencrypt_records(vault, jsonb_build_array(
      jsonb_build_object('id', rec1, 'hlc', '000000000000010:0000:aaaa', 'iv', 'iv', 'ct', repeat('x', 5000), 'keyVersion', 2)));
    raise exception 'Umschluesseln ueber das Kontingent haette scheitern muessen';
  exception when sqlstate 'TP006' then null;
  end;

  -- Gleich groß wie vorher, wie bei echtem Umschlüsseln: geht durch.
  select public.reencrypt_records(vault, jsonb_build_array(
    jsonb_build_object('id', rec1, 'hlc', '000000000000010:0000:aaaa', 'iv', 'IV', 'ct', repeat('c', 100), 'keyVersion', 2),
    jsonb_build_object('id', rec2, 'hlc', '000000000000010:0000:aaaa', 'iv', 'IV', 'ct', repeat('d', 100), 'keyVersion', 2))) into n;
  assert n = 2, 'Umschluesseln in gleicher Groesse muss gehen';
  reset role;

  assert (select ct from public.records where id = rec1) = repeat('c', 100), 'Der Ciphertext muss ersetzt sein';
  raise notice 'Umschluesseln: Kontingent - bestanden';
end $$;

-- Ersetzen eines Anhangs: höchstens bis zum Kontingent, ohne die ersetzte Datei mitzuzählen.
do $$
declare
  vault text := 'a8000000-0000-4000-8000-000000000002';
  voll  bigint := public.attachment_quota_bytes();
begin
  perform set_config('request.jwt.claims', json_build_object('sub', 'a8000000-0000-4000-8000-000000000001')::text, true);
  set local role authenticated;

  insert into storage.objects (bucket_id, name, metadata) values
    ('attachments', vault || '/t/klein1', '{"size": 10}'),
    ('attachments', vault || '/t/klein2', '{"size": 10}');

  -- Ersetzen geht, solange der Rest des Vaults unter der Grenze liegt – wie beim Hochladen
  -- auch, wenn die neue Datei ihn darüber bringt (höchstens um eine Datei).
  update storage.objects set metadata = jsonb_build_object('size', voll)
  where name = vault || '/t/klein1';

  -- Ohne klein2 ist der Vault jetzt voll: das Ersetzen von klein2 darf nicht durch.
  begin
    update storage.objects set metadata = '{"size": 5243904}' where name = vault || '/t/klein2';
    raise exception 'Ersetzen ueber das Kontingent haette scheitern muessen';
  exception when insufficient_privilege then null;
  end;

  -- Die Rotation eines vollen Vaults: dieselbe Datei in gleicher Größe neu. Ohne sie zählt
  -- nur klein2, das geht durch.
  update storage.objects set metadata = jsonb_build_object('size', voll)
  where name = vault || '/t/klein1';
  reset role;

  assert (select (metadata->>'size')::bigint from storage.objects where name = vault || '/t/klein2') = 10,
    'Die zweite Datei darf nicht ersetzt sein';
  raise notice 'Anhaenge ersetzen: Kontingent - bestanden';
end $$;

update private.settings set record_quota_bytes = 52428800;
delete from storage.objects where name like 'a8000000-0000-4000-8000-000000000002/%';
delete from public.records where vault_id = 'a8000000-0000-4000-8000-000000000002';
delete from public.subscriptions where provider_sub_id in ('sub_q1', 'sub_q9');
delete from public.vault_members where vault_id = 'a8000000-0000-4000-8000-000000000002';
delete from public.vaults where id = 'a8000000-0000-4000-8000-000000000002';
delete from auth.users where id in ('a8000000-0000-4000-8000-000000000001', 'a8000000-0000-4000-8000-000000000009');
