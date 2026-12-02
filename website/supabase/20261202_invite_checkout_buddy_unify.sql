-- Unify Early Access kit checkout and app/site buddy claims on single-use member invite codes.
-- Safe to run multiple times (idempotent) in the Inside 75 Supabase SQL Editor:
--   https://supabase.com/dashboard/project/fmyjsfixxmobdrhefuzl/sql/new
--
-- Fixes two collisions on max_uses = 1 member invite codes (75-XXXXXX):
--   1. Friend signs in first (buddy claim -> uses_count = 1), then orders a kit on 75golf.com
--      with the same email: complete_early_access_order now allows that same claimer to place
--      their 1 order and returns/tops up their 5 links without minting 10.
--   2. Friend orders a kit first (uses_count = 1, claimed_by_email set), then later signs into
--      the Inside 75 app or 75golf.com with that email: ensure_member_invites automatically
--      links them as mutual buddies in public.friendships, and claim_early_access_invite
--      succeeds instead of returning already_used.
--   3. Different users/emails are still blocked once the code is used (single-use preserved).

create or replace function public.complete_early_access_order(
  p_used_code text,
  p_buyer_email text,
  p_order_ref text,
  p_kit_summary text default '',
  p_shipping_state text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_code text := upper(regexp_replace(coalesce(p_used_code, ''), '[^A-Za-z0-9-]', '', 'g'));
  v_email text := lower(trim(coalesce(p_buyer_email, '')));
  v_ref text := upper(trim(coalesce(p_order_ref, '')));
  v_existing text[];
  v_invite record;
  v_fresh boolean := false;
  v_same_claimer boolean := false;
  v_buyer_uid uuid := null;
  v_have int := 0;
  v_need int := 0;
  v_codes text[] := array[]::text[];
  v_cand text;
  v_tries int;
begin
  if v_email = '' or position('@' in v_email) = 0 or v_ref = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_input');
  end if;

  if exists (select 1 from public.early_access_orders where order_ref = v_ref) then
    select coalesce(array_agg(code order by created_at, code), array[]::text[])
      into v_existing
      from (
        select code, created_at
          from public.early_access_invites
         where (order_ref = v_ref or (lower(owner_email) = v_email and kind = 'member' and active = true))
         order by created_at asc, code asc
         limit 5
      ) sub;
    return jsonb_build_object('ok', true, 'order_ref', v_ref, 'codes', to_jsonb(v_existing));
  end if;

  select code, kind, max_uses, uses_count, claimed_by_email, claimed_by_user_id
    into v_invite
    from public.early_access_invites
   where code = v_code
     and active = true
     for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'invalid_or_used_code');
  end if;

  v_fresh := (v_invite.uses_count < v_invite.max_uses);
  v_same_claimer := (
    v_invite.kind = 'member'
    and lower(coalesce(v_invite.claimed_by_email, '')) = v_email
    and not exists (select 1 from public.early_access_orders where used_code = v_invite.code)
  );

  if not v_fresh and not v_same_claimer then
    return jsonb_build_object('ok', false, 'error', 'invalid_or_used_code');
  end if;

  if v_fresh then
    update public.early_access_invites
       set uses_count = uses_count + 1,
           claimed_by_email = case when kind = 'member' then v_email else claimed_by_email end,
           claimed_at = case when kind = 'member' then coalesce(claimed_at, now()) else claimed_at end
     where code = v_invite.code;
  end if;

  insert into public.early_access_orders (order_ref, buyer_email, used_code, kit_summary, shipping_state)
  values (v_ref, v_email, v_invite.code, left(coalesce(p_kit_summary, ''), 120), left(upper(trim(coalesce(p_shipping_state, ''))), 24));

  -- Reuse existing owner_user_id if this buyer already signed in, and top up to 5 total member codes
  if v_same_claimer and v_invite.claimed_by_user_id is not null then
    v_buyer_uid := v_invite.claimed_by_user_id;
  else
    select owner_user_id
      into v_buyer_uid
      from public.early_access_invites
     where lower(owner_email) = v_email
       and owner_user_id is not null
       and kind = 'member'
       and active = true
     limit 1;
  end if;

  select count(*)
    into v_have
    from public.early_access_invites
   where kind = 'member'
     and active = true
     and (
       lower(owner_email) = v_email
       or (v_buyer_uid is not null and owner_user_id = v_buyer_uid)
     );

  v_need := greatest(0, 5 - v_have);
  for i in 1..v_need loop
    v_tries := 0;
    loop
      v_tries := v_tries + 1;
      v_cand := '75-' || lpad((floor(random() * 900000)::int + 100000)::text, 6, '0');
      begin
        insert into public.early_access_invites (code, kind, owner_email, owner_user_id, order_ref, max_uses)
        values (v_cand, 'member', v_email, v_buyer_uid, v_ref, 1);
        exit;
      exception when unique_violation then
        if v_tries > 20 then
          raise;
        end if;
      end;
    end loop;
  end loop;

  select coalesce(array_agg(code order by created_at, code), array[]::text[])
    into v_codes
    from (
      select code, created_at
        from public.early_access_invites
       where kind = 'member'
         and active = true
         and (
           lower(owner_email) = v_email
           or (v_buyer_uid is not null and owner_user_id = v_buyer_uid)
         )
       order by created_at asc, code asc
       limit 5
    ) sub;

  return jsonb_build_object('ok', true, 'order_ref', v_ref, 'codes', to_jsonb(v_codes));
end;
$$;
revoke all on function public.complete_early_access_order(text, text, text, text, text) from public;
grant execute on function public.complete_early_access_order(text, text, text, text, text) to anon, authenticated;

create or replace function public.claim_early_access_invite(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_anon boolean := coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false);
  v_email text := lower(coalesce((select auth.jwt() ->> 'email'), ''));
  v_clean text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9-]', '', 'g'));
  v_inv record;
  v_fresh boolean := false;
  v_same_buyer boolean := false;
  v_inviter_name text := '';
begin
  if v_uid is null or v_anon then
    return jsonb_build_object('ok', false, 'error', 'sign_in_required');
  end if;
  if v_clean = '' then
    return jsonb_build_object('ok', false, 'error', 'invalid_code');
  end if;

  select * into v_inv
    from public.early_access_invites
   where code = v_clean
     and active = true
     for update;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'invalid_code');
  end if;

  -- Idempotent if this user already claimed this exact code
  if v_inv.claimed_by_user_id = v_uid then
    if v_inv.owner_user_id is not null then
      select coalesce(display_name, '') into v_inviter_name
        from public.profiles where user_id = v_inv.owner_user_id;
    end if;
    return jsonb_build_object('ok', true, 'code', v_inv.code, 'already_claimed', true, 'inviter_name', coalesce(v_inviter_name, ''));
  end if;

  if v_inv.owner_user_id = v_uid then
    return jsonb_build_object('ok', false, 'error', 'own_invite');
  end if;

  v_fresh := (v_inv.uses_count < v_inv.max_uses);
  v_same_buyer := (
    v_inv.kind = 'member'
    and v_inv.claimed_by_user_id is null
    and v_email <> ''
    and lower(coalesce(v_inv.claimed_by_email, '')) = v_email
  );

  if not v_fresh and not v_same_buyer then
    return jsonb_build_object('ok', false, 'error', 'already_used');
  end if;

  if v_inv.kind = 'member' then
    if v_fresh then
      update public.early_access_invites
         set uses_count = uses_count + 1,
             claimed_by_user_id = v_uid,
             claimed_by_email = case when v_email <> '' then v_email else claimed_by_email end,
             claimed_at = coalesce(claimed_at, now())
       where code = v_inv.code;
    else
      update public.early_access_invites
         set claimed_by_user_id = v_uid
       where code = v_inv.code;
    end if;
  end if;

  -- Build the mutual friends graph automatically from Day 1
  if v_inv.owner_user_id is not null and v_inv.owner_user_id <> v_uid then
    insert into public.friendships (user_id, friend_id, source, invite_code)
    values
      (v_inv.owner_user_id, v_uid, 'invite', v_inv.code),
      (v_uid, v_inv.owner_user_id, 'invite', v_inv.code)
    on conflict (user_id, friend_id) do nothing;

    select coalesce(display_name, '') into v_inviter_name
      from public.profiles where user_id = v_inv.owner_user_id;
  end if;

  return jsonb_build_object('ok', true, 'code', v_inv.code, 'kind', v_inv.kind, 'inviter_name', coalesce(v_inviter_name, ''));
end;
$$;
revoke all on function public.claim_early_access_invite(text) from public, anon;
grant execute on function public.claim_early_access_invite(text) to authenticated;

create or replace function public.ensure_member_invites()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
  v_anon boolean := coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false);
  v_email text := lower(coalesce((select auth.jwt() ->> 'email'), ''));
  v_have integer := 0;
  v_need integer := 0;
  v_cand text;
  v_tries integer;
  v_rec record;
begin
  if v_uid is null or v_anon then
    return jsonb_build_object('ok', false, 'error', 'sign_in_required');
  end if;

  if v_email <> '' then
    -- 1. Attach any order-minted invites owned by this user's email
    update public.early_access_invites
       set owner_user_id = v_uid
     where lower(owner_email) = v_email
       and owner_user_id is null
       and kind = 'member';

    -- 2. Auto-connect buddies for any invite this email already used at website checkout
    for v_rec in
      select code, owner_user_id
        from public.early_access_invites
       where lower(claimed_by_email) = v_email
         and claimed_by_user_id is null
         and kind = 'member'
    loop
      update public.early_access_invites
         set claimed_by_user_id = v_uid
       where code = v_rec.code;

      if v_rec.owner_user_id is not null and v_rec.owner_user_id <> v_uid then
        insert into public.friendships (user_id, friend_id, source, invite_code)
        values
          (v_rec.owner_user_id, v_uid, 'invite', v_rec.code),
          (v_uid, v_rec.owner_user_id, 'invite', v_rec.code)
        on conflict (user_id, friend_id) do nothing;
      end if;
    end loop;
  end if;

  select count(*) into v_have
    from public.early_access_invites
   where owner_user_id = v_uid
     and kind = 'member'
     and active = true;

  v_need := greatest(0, 5 - v_have);
  for i in 1..v_need loop
    v_tries := 0;
    loop
      v_tries := v_tries + 1;
      v_cand := '75-' || lpad((floor(random() * 900000)::int + 100000)::text, 6, '0');
      begin
        insert into public.early_access_invites (code, kind, owner_email, owner_user_id, max_uses)
        values (v_cand, 'member', case when v_email <> '' then v_email else 'member@75golf.com' end, v_uid, 1);
        exit;
      exception when unique_violation then
        if v_tries > 20 then
          raise;
        end if;
      end;
    end loop;
  end loop;

  return jsonb_build_object('ok', true, 'total', v_have + v_need);
end;
$$;
revoke all on function public.ensure_member_invites() from public, anon;
grant execute on function public.ensure_member_invites() to authenticated;
