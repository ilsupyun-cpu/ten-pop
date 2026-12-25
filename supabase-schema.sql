-- ============================================================
-- 텐 팝 (Ten Pop) — Supabase 스키마 (닉네임만으로 전체 랭킹)
-- Supabase 대시보드 → SQL Editor 에 이 파일 전체를 붙여넣고 Run 하세요.
-- · 처음 만드는 프로젝트에도,
-- · 로그인 버전을 이미 실행한 기존 프로젝트에도
-- 여러 번 실행해도 안전하도록 작성했습니다 (if not exists / drop ... if exists).
-- ============================================================

-- 1) 프로필 (로그인 버전에서 쓰던 표 — 남아 있어도 무해)
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 1 and 24),
  created_at timestamptz not null default now()
);

-- 2) 점수 (한 판마다 한 줄 — 닉네임만 저장, 로그인 불필요)
create table if not exists public.scores (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 1 and 24),
  score int not null check (score >= 0 and score <= 10000000),
  level int not null default 1,
  best_combo int not null default 1,
  created_at timestamptz not null default now()
);

-- 기존(로그인 버전) 표에서도 user_id 없이 저장할 수 있게 이전
alter table public.scores alter column user_id drop not null;

-- 3) TOP 20 랭킹용 인덱스 (점수 높은 순 → 먼저 이룬 기록 순)
create index if not exists scores_leaderboard_idx
  on public.scores (score desc, created_at asc);

-- 같은 닉네임 최고 기록 조회용
create index if not exists scores_nickname_best_idx
  on public.scores (nickname, score desc, created_at asc);

-- 내 최고 기록 조회용 (로그인 버전 호환)
create index if not exists scores_user_best_idx
  on public.scores (user_id, score desc, created_at asc);

-- ============================================================
-- 4) Row Level Security (RLS)
--    · 누구나(로그인 전 포함) 랭킹과 프로필을 읽을 수 있음
--    · 누구나(anon 포함) 자기 점수 한 줄을 넣을 수 있음 — 닉네임만 있으면 됨
--    · 로그인한 본인(auth.uid())의 기존 프로필·점수 고치기는 그대로 유지
-- ============================================================
alter table public.profiles enable row level security;
alter table public.scores enable row level security;

-- profiles
drop policy if exists "profiles are public" on public.profiles;
create policy "profiles are public"
  on public.profiles for select
  using (true);

drop policy if exists "users insert own profile" on public.profiles;
create policy "users insert own profile"
  on public.profiles for insert
  to authenticated
  with check (auth.uid() = id);

drop policy if exists "users update own profile" on public.profiles;
create policy "users update own profile"
  on public.profiles for update
  to authenticated
  using (auth.uid() = id)
  with check (auth.uid() = id);

-- scores: 읽기
drop policy if exists "scores are public" on public.scores;
create policy "scores are public"
  on public.scores for select
  using (true);

-- scores: 닉네임만으로 쓰기 (로그인 없이 anon 도 가능)
drop policy if exists "users insert own score" on public.scores;
drop policy if exists "anyone can insert score" on public.scores;
create policy "anyone can insert score"
  on public.scores for insert
  to anon, authenticated
  with check (
    score >= 0 and score <= 10000000
    and char_length(nickname) between 1 and 24
  );

-- scores: 로그인 버전 호환 (본인 점수 고치기/지우기)
drop policy if exists "users update own score" on public.scores;
create policy "users update own score"
  on public.scores for update
  to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

drop policy if exists "users delete own score" on public.scores;
create policy "users delete own score"
  on public.scores for delete
  to authenticated
  using (auth.uid() = user_id);

-- ============================================================
-- 5) GRANT — anon(로그인 안 한 방문자)도 랭킹 읽기 + 점수 한 줄 쓰기
-- ============================================================
grant select, insert on public.scores to anon, authenticated;
grant update, delete on public.scores to authenticated;
grant usage, select on sequence public.scores_id_seq to anon, authenticated;

grant select on public.profiles to anon, authenticated;
grant insert, update on public.profiles to authenticated;

-- ============================================================
-- 6) 회원가입 시 프로필 자동 생성 트리거 (로그인 버전 호환)
--    (닉네임: nickname → full_name → name → 이메일 앞부분 → '플레이어')
-- ============================================================
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, nickname)
  values (
    new.id,
    left(
      coalesce(
        nullif(trim(new.raw_user_meta_data->>'nickname'), ''),
        nullif(trim(new.raw_user_meta_data->>'full_name'), ''),
        nullif(trim(new.raw_user_meta_data->>'name'), ''),
        nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
        '플레이어'
      ),
      24
    )
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ============================================================
-- 7) 닉네임 금칙어 검사 트리거 (서버 쪽 2차 차단)
--    · 소문자로 바꾸고 공백·기호·숫자·제로폭 문자를 지운 뒤 검사
--    · 걸리면 에러코드 22023 "사용할 수 없는 닉네임입니다."
-- ============================================================
create or replace function public.check_nickname_clean()
returns trigger
language plpgsql
as $$
declare
  raw_lower text;
  flat text;
  bad_pattern text;
begin
  raw_lower := lower(coalesce(new.nickname, ''));

  -- 한글·영문 소문자만 남기고 공백·구두점·기호·숫자·제로폭 문자를 모두 제거
  -- (앱 쪽 normalizeNickForFilter 와 같은 정규화)
  flat := regexp_replace(raw_lower, '[^a-z가-힣ㄱ-ㅎㅏ-ㅣ]', '', 'g');

  bad_pattern :=
    '시발|씨발|씨팔|시팔|씨바|시바|씨빨|시빨|씨부랄|시부랄|부랄|좃|좆|엠창|' ||
    '병신|빙신|지랄|존나|졸라|자지|보지|섹스|쎅스|색스|야동|야설|야한|야사|' ||
    '성인|음란|음부|음경|성기|자위|포르노|오나홀|딜도|가슴|젖|꼭지|젖꼭지|' ||
    '빠구리|떡치|걸레|창녀|창남|창놈|호빠|매춘|강간|성폭행|성추행|강제추행|' ||
    '몰카|따먹|개새끼|개색|개세|새끼|색끼|썅|썅년|쌍년|쌍놈|미친년|미친놈|' ||
    '미친새|느금|니애미|니애비|애미|애비|꺼져|죽어|뒈져|뒤져|엿먹|후장|항문|' ||
    '똥꼬|정액|정자|발정|발기|변태|노출|알몸|나체|오르가즘|조건만남|원조교제|' ||
    '오피|유흥|텐프로|룸싸롱|ㅅㅂ|ㅆㅂ|ㅂㅅ|ㅈㄹ|ㄲㅈ|ㅁㅊ|ㄴㄱㅁ|ㅅㄲ|ㅂㅈ|ㅈㅈ|ㅅㅅ|' ||
    'fuck|fucking|fucker|shit|bitch|porn|pussy|dick|cock|boob|boobs|nude|nudes|' ||
    'sexy|hentai|dildo|penis|vagina|orgasm|masturbat|rape|rapist|slut|whore|cunt|' ||
    'nigger|nigga|faggot|asshole|blowjob|handjob|bdsm|titties|cumshot';

  if flat ~ ('(' || bad_pattern || ')')
     or raw_lower ~ '(ㅅㅂ|ㅆㅂ|ㅂㅅ|ㅈㄹ|ㄲㅈ|ㅁㅊ|ㄴㄱㅁ|ㅅㄲ)'
     or raw_lower ~ '(^|[^a-z])(sex|ass|av|xxx|milf)([^a-z]|$)' then
    raise exception '사용할 수 없는 닉네임입니다.' using errcode = '22023';
  end if;

  return new;
end;
$$;

drop trigger if exists check_nickname_clean on public.scores;
create trigger check_nickname_clean
  before insert or update on public.scores
  for each row execute function public.check_nickname_clean();

-- ============================================================
-- 8) Realtime: 새 점수가 올라오면 열려 있는 랭킹이 바로 새로고침됨
--    (Realtime 미지원 환경에서는 조용히 건너뜀)
-- ============================================================
do $$
begin
  alter publication supabase_realtime add table public.scores;
exception when others then
  raise notice 'supabase_realtime 설정을 건너뜀: %', sqlerrm;
end $$;

-- ============================================================
-- 9) 참고
--    · 이제 게임에는 이메일·비밀번호·구글 로그인이 없습니다.
--      Supabase 대시보드 → Authentication → Providers 에서 Google/Email 을
--      꺼 두어도 게임은 그대로 동작합니다.
--    · 기존 로그인 버전에서 만든 profiles 표와 트리거는 그대로 두었습니다.
-- ============================================================
