-- 네이버웍스 로그인
--  · 계정마다 네이버웍스 이메일을 등록해 두고, 그 이메일로 네이버웍스 로그인을 하면 그 계정으로 들어와요.
--  · 네이버웍스와 주고받는 일(state·코드 교환·UserInfo)은 Edge Function(gift-naverworks)이 해요.
--    아래 gift_nw_state_new / gift_nw_state_take / gift_nw_login 은 그 함수(서비스 키)만 부를 수 있어요.
--  · 브라우저는 1회용·1분짜리 입장권(ticket)만 받아서 gift_nw_redeem 으로 세션 토큰과 바꿔요.

alter table private.gift_accounts add column if not exists nw_email text;
create unique index if not exists gift_accounts_nw_email_uq on private.gift_accounts(lower(nw_email)) where nw_email is not null;

-- 로그인 시작 때 만든 state (해시만 저장, 10분, 1회용)
create table if not exists private.gift_nw_states (
  state_hash  text primary key,
  created_at  timestamptz not null default now(),
  used_at     timestamptz
);
-- 브라우저에 넘겨주는 1회용 입장권 (해시만 저장, 1분, 1회용)
create table if not exists private.gift_nw_tickets (
  ticket_hash text primary key,
  account_id  text not null references private.gift_accounts(id),
  expires_at  timestamptz not null,
  used_at     timestamptz
);
alter table private.gift_nw_states  enable row level security;
alter table private.gift_nw_tickets enable row level security;
revoke all on private.gift_nw_states, private.gift_nw_tickets from anon, authenticated;

-- 로그인 기록에 경로(아이디/네이버웍스) 남기기
alter table private.gift_login_attempts add column if not exists via text;

-- [Edge Function 전용] state 저장
create or replace function public.gift_nw_state_new(p_state text) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if length(coalesce(p_state, '')) < 32 then raise exception 'bad state'; end if;
  -- 오래된 state 는 쓴 것으로 표시해 두기(지우지 않음)
  update private.gift_nw_states set used_at = now() where used_at is null and created_at < now() - interval '1 day';
  insert into private.gift_nw_states(state_hash) values (private.gift_hash(p_state));
  return true;
end $$;

-- [Edge Function 전용] state 확인 + 사용 처리. 없거나, 썼거나, 10분 지났으면 false
create or replace function public.gift_nw_state_take(p_state text) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  update private.gift_nw_states set used_at = now()
   where state_hash = private.gift_hash(coalesce(p_state, '')) and used_at is null and created_at > now() - interval '10 minutes';
  return found;
end $$;

-- [Edge Function 전용] 네이버웍스에서 확인된 이메일로 계정을 찾아 1회용 입장권 발급
create or replace function public.gift_nw_login(p_email text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_acc private.gift_accounts; v_ticket text;
begin
  if v_email = '' then return jsonb_build_object('ok', false, 'error', '네이버웍스에서 이메일을 받지 못했어요.'); end if;
  select * into v_acc from private.gift_accounts where lower(nw_email) = v_email;
  if v_acc.id is null then
    insert into private.gift_login_attempts(ip, account_id, ok, via) values (null, left(v_email, 60), false, 'naverworks');
    return jsonb_build_object('ok', false, 'error', '검수 웹에 등록되지 않은 네이버웍스 계정이에요(' || v_email || '). 관리자에게 계정 등록을 요청해 주세요.');
  end if;
  if not v_acc.enabled then
    insert into private.gift_login_attempts(ip, account_id, ok, via) values (null, v_acc.id, false, 'naverworks');
    return jsonb_build_object('ok', false, 'error', '사용이 중지된 계정이에요. 관리자에게 문의해 주세요.');
  end if;
  v_ticket := encode(extensions.gen_random_bytes(24), 'hex');
  insert into private.gift_nw_tickets(ticket_hash, account_id, expires_at) values (private.gift_hash(v_ticket), v_acc.id, now() + interval '1 minute');
  return jsonb_build_object('ok', true, 'ticket', v_ticket);
end $$;

-- [브라우저] 입장권 → 세션 토큰. gift_login 과 같은 모양으로 돌려줘요
create or replace function public.gift_nw_redeem(p_ticket text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_acc_id text; v_acc private.gift_accounts; v_token text;
begin
  update private.gift_nw_tickets set used_at = now()
   where ticket_hash = private.gift_hash(coalesce(p_ticket, '')) and used_at is null and expires_at > now()
  returning account_id into v_acc_id;
  if v_acc_id is null then
    return jsonb_build_object('ok', false, 'error', '로그인 확인 시간이 지났어요. 다시 [네이버웍스로 로그인]을 눌러주세요.');
  end if;
  select * into v_acc from private.gift_accounts where id = v_acc_id and enabled;
  if v_acc.id is null then return jsonb_build_object('ok', false, 'error', '사용이 중지된 계정이에요.'); end if;
  insert into private.gift_login_attempts(ip, account_id, ok, via) values (null, v_acc.id, true, 'naverworks');
  v_token := encode(extensions.gen_random_bytes(24), 'hex');
  insert into private.gift_sessions(token_hash, account_id, expires_at) values (private.gift_hash(v_token), v_acc.id, now() + interval '8 hours');
  update private.gift_accounts set last_login_at = now() where id = v_acc.id;
  -- 네이버웍스로 들어오면 비밀번호 변경 요구는 건너뜀
  return jsonb_build_object('ok', true, 'token', v_token, 'mustChange', false,
    'user', jsonb_build_object('id', v_acc.id, 'name', coalesce(nullif(v_acc.name, ''), v_acc.id), 'role', v_acc.role));
end $$;

-- 계정 목록에 네이버웍스 이메일 추가
create or replace function public.gift_account_list(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a private.gift_accounts := private.gift_auth(p_token, true);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'role', x.role, 'enabled', x.enabled,
           'mustChange', x.must_change, 'lastLogin', private.gift_fmt(x.last_login_at), 'nwEmail', coalesce(x.nw_email, ''))
           order by x.enabled desc, x.role, x.id)
         from private.gift_accounts x), '[]'::jsonb);
end $$;

-- 계정 저장에 네이버웍스 이메일 추가 (비우면 연결 해제)
drop function if exists public.gift_account_save(text, text, text, text, text, boolean);
create or replace function public.gift_account_save(p_token text, p_id text, p_name text, p_password text, p_role text, p_enabled boolean, p_nw_email text default null)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare a private.gift_accounts := private.gift_auth(p_token, true); v_id text := btrim(coalesce(p_id, ''));
        v_nw text := nullif(lower(btrim(coalesce(p_nw_email, ''))), '');
begin
  if v_id !~ '^[A-Za-z0-9._-]{2,40}$' then raise exception '아이디는 영문·숫자·._- 로 2~40자여야 해요.'; end if;
  if coalesce(p_role, 'user') not in ('admin', 'user') then raise exception '권한 값이 잘못됐어요.'; end if;
  if v_nw is not null and v_nw !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception '네이버웍스 이메일 형식이 맞지 않아요.'; end if;
  if v_nw is not null and exists (select 1 from private.gift_accounts where lower(nw_email) = v_nw and id <> v_id) then
    raise exception '이 네이버웍스 이메일은 다른 계정에 이미 연결돼 있어요.';
  end if;
  if v_id = a.id and (coalesce(p_role, 'user') <> 'admin' or not coalesce(p_enabled, true)) then
    raise exception '내 계정의 관리자 권한은 내리거나 중지할 수 없어요.';
  end if;
  if exists (select 1 from private.gift_accounts where id = v_id) then
    update private.gift_accounts
       set name = coalesce(p_name, name), role = coalesce(p_role, role), enabled = coalesce(p_enabled, enabled),
           nw_email = case when p_nw_email is null then nw_email else v_nw end,
           pw_hash = case when coalesce(p_password, '') <> '' then extensions.crypt(p_password, extensions.gen_salt('bf')) else pw_hash end,
           must_change = case when coalesce(p_password, '') <> '' then true else must_change end
     where id = v_id;
    if coalesce(p_password, '') <> '' or not coalesce(p_enabled, true) then
      update private.gift_sessions set expires_at = now() where account_id = v_id and expires_at > now();
    end if;
  else
    -- 네이버웍스로만 쓰는 계정은 비밀번호 없이 만들 수 있음(임의 비밀번호로 잠가 둠)
    if length(coalesce(p_password, '')) < 6 and v_nw is null then raise exception '새 계정은 비밀번호(6자 이상)나 네이버웍스 이메일 중 하나는 넣어주세요.'; end if;
    insert into private.gift_accounts(id, name, pw_hash, role, enabled, must_change, nw_email)
    values (v_id, coalesce(p_name, ''),
            extensions.crypt(case when length(coalesce(p_password, '')) >= 6 then p_password else encode(extensions.gen_random_bytes(24), 'hex') end, extensions.gen_salt('bf')),
            coalesce(p_role, 'user'), coalesce(p_enabled, true), length(coalesce(p_password, '')) >= 6, v_nw);
  end if;
  return true;
end $$;

revoke all on function public.gift_nw_state_new(text), public.gift_nw_state_take(text), public.gift_nw_login(text) from public, anon, authenticated;
grant execute on function public.gift_nw_state_new(text), public.gift_nw_state_take(text), public.gift_nw_login(text) to service_role;
revoke all on function public.gift_nw_redeem(text), public.gift_account_save(text, text, text, text, text, boolean, text) from public;
grant execute on function public.gift_nw_redeem(text), public.gift_account_save(text, text, text, text, text, boolean, text) to anon, authenticated;
