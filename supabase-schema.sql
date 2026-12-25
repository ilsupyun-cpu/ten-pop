-- ============================================================
-- 텐 팝 (Ten Pop) — Supabase 스키마
-- Supabase 대시보드 → SQL Editor 에 이 파일 전체를 붙여넣고 Run 하세요.
-- 여러 번 실행해도 안전하도록 작성했습니다 (if not exists / drop ... if exists).
-- ============================================================

-- 1) 프로필 (닉네임)
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 1 and 24),
  created_at timestamptz not null default now()
);

-- 2) 점수 (한 판마다 한 줄)
create table if not exists public.scores (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 1 and 24),
  score int not null check (score >= 0 and score <= 10000000),
  level int not null default 1,
  best_combo int not null default 1,
  created_at timestamptz not null default now()
);

-- 3) TOP 20 랭킹용 인덱스 (점수 높은 순 → 먼저 이룬 기록 순)
create index if not exists scores_leaderboard_idx
  on public.scores (score desc, created_at asc);

-- 내 최고 기록 조회용
create index if not exists scores_user_best_idx
  on public.scores (user_id, score desc, created_at asc);

-- ============================================================
-- 4) Row Level Security (RLS)
--    · 누구나(로그인 전 포함) 랭킹과 프로필을 읽을 수 있음
--    · 로그인한 본인(auth.uid())만 자기 프로필·점수를 넣고 고칠 수 있음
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

-- scores
drop policy if exists "scores are public" on public.scores;
create policy "scores are public"
  on public.scores for select
  using (true);

drop policy if exists "users insert own score" on public.scores;
create policy "users insert own score"
  on public.scores for insert
  to authenticated
  with check (auth.uid() = user_id);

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
-- 5) 회원가입 시 프로필 자동 생성 트리거
--    (닉네임은 signUp options.data.nickname → raw_user_meta_data 에 들어옴)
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
-- 6) Realtime: 새 점수가 올라오면 열려 있는 랭킹이 바로 새로고침됨
--    (Realtime 미지원 환경에서는 조용히 건너뜀)
-- ============================================================
do $$
begin
  alter publication supabase_realtime add table public.scores;
exception when others then
  raise notice 'supabase_realtime 설정을 건너뜀: %', sqlerrm;
end $$;

-- ============================================================
-- 7) (선택) 이메일 확인 없이 바로 가입·로그인하게 하려면
--    Supabase 대시보드 → Authentication → Providers → Email 에서
--    "Confirm email" 을 끄면 됩니다. 켜 둔 경우 가입 후 메일 확인이 필요합니다.
-- ============================================================
