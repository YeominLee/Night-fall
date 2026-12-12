-- NIGHTFALL: separate normalized asynchronous arena prototype.
-- Run only in a NEW Supabase test project. Not a production migration.
-- All state changes happen in authenticated RPCs; no client table access.
create table public.nf_players (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 2 and 16),
  job text not null check (job in ('warrior','mage','archer')),
  stance text not null check (stance in ('attack','guard','skill')),
  rating int not null default 1000 check (rating >= 0),
  wins int not null default 0, losses int not null default 0,
  created_at timestamptz not null default now()
);
create unique index nf_unique_nick on public.nf_players (lower(nickname));
create table public.nf_matches (
  id bigint generated always as identity primary key,
  challenger uuid not null references public.nf_players(id) on delete cascade,
  defender uuid not null references public.nf_players(id) on delete cascade,
  result text not null check (result in ('win','loss','draw')),
  created_at timestamptz not null default now()
);
create index nf_match_challenger_time on public.nf_matches(challenger,created_at);
alter table public.nf_players enable row level security;
alter table public.nf_matches enable row level security;
revoke all on public.nf_players, public.nf_matches from anon, authenticated;

create function public.nf_register(p_nick text,p_job text,p_stance text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare u uuid:=auth.uid(); p public.nf_players;
begin
 if u is null then raise exception 'Login required'; end if;
 if p_nick is null or char_length(btrim(p_nick)) not between 2 and 16 or p_job is null or p_job not in ('warrior','mage','archer') or p_stance is null or p_stance not in ('attack','guard','skill') then raise exception 'Invalid profile'; end if;
 perform pg_advisory_xact_lock(74824519);
 insert into public.nf_players(id,nickname,job,stance) values(u,btrim(p_nick),p_job,p_stance)
 on conflict(id) do update set stance=excluded.stance;
 select * into p from public.nf_players where id=u;
 return jsonb_build_object('nickname',p.nickname,'job',p.job,'stance',p.stance,'rating',p.rating,'wins',p.wins,'losses',p.losses);
end $$;

create function public.nf_me() returns jsonb language sql stable security definer set search_path=pg_catalog as $$
 select jsonb_build_object('nickname',nickname,'job',job,'stance',stance,'rating',rating,'wins',wins,'losses',losses) from public.nf_players where id=auth.uid();
$$;
create function public.nf_leaderboard() returns table(nickname text,job text,rating int,wins int,losses int)
language sql stable security definer set search_path=pg_catalog as $$
 select p.nickname,p.job,p.rating,p.wins,p.losses from public.nf_players p where auth.uid() is not null order by p.rating desc,p.wins desc,p.nickname limit 30;
$$;
create function public.nf_opponents() returns table(opponent_id uuid,nickname text,job text,rating int)
language sql stable security definer set search_path=pg_catalog as $$
 select p.id,p.nickname,p.job,p.rating from public.nf_players p join public.nf_players me on me.id=auth.uid() where p.id<>me.id and abs(p.rating-me.rating)<=250
 and not exists(select 1 from public.nf_matches m where m.challenger=me.id and m.defender=p.id and m.created_at>=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC')
 order by abs(p.rating-me.rating),p.id limit 12;
$$;
create function public.nf_challenge(p_opponent uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare u uuid:=auth.uid(); a public.nf_players; b public.nf_players; ah int; bh int; aa int; ba int; ad int; bd int; am numeric; bm numeric; ac numeric; bc numeric; da int; db int; r int; res text; change_a int; change_b int; matchid bigint; logs jsonb:='[]'::jsonb; today timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC';
begin
 if u is null or p_opponent is null or u=p_opponent then raise exception 'Invalid opponent'; end if;
 -- Coarse global lock makes this simple prototype race-safe; replace for scale.
 perform pg_advisory_xact_lock(74824519);
 select * into a from public.nf_players where id=u; select * into b from public.nf_players where id=p_opponent;
 if a.id is null or b.id is null or abs(a.rating-b.rating)>250 then raise exception 'Opponent unavailable'; end if;
 if (select count(*) from public.nf_matches where challenger=u and created_at>=today)>=10 then raise exception 'Daily limit reached'; end if;
 if exists(select 1 from public.nf_matches where challenger=u and defender=b.id and created_at>=today) then raise exception 'Already challenged today'; end if;
 if exists(select 1 from public.nf_matches where challenger=u and created_at>now()-interval '10 seconds') then raise exception 'Wait 10 seconds'; end if;
 ah:=case a.job when 'warrior' then 265 when 'mage' then 230 else 243 end; bh:=case b.job when 'warrior' then 265 when 'mage' then 230 else 243 end;
 aa:=case a.job when 'warrior' then 58 when 'mage' then 66 else 61 end; ba:=case b.job when 'warrior' then 58 when 'mage' then 66 else 61 end;
 ad:=case a.job when 'warrior' then 26 when 'mage' then 22 else 23 end; bd:=case b.job when 'warrior' then 26 when 'mage' then 22 else 23 end;
 am:=case a.stance when 'attack' then 1.0 when 'guard' then .78 else 1.15 end; bm:=case b.stance when 'attack' then 1.0 when 'guard' then .78 else 1.15 end;
 ac:=case a.stance when 'guard' then .7 when 'skill' then 1.1 else 1.0 end; bc:=case b.stance when 'guard' then .7 when 'skill' then 1.1 else 1.0 end;
 -- Both players attack simultaneously. Client never supplies stats or outcome.
 for r in 1..12 loop
   da:=greatest(1,round((aa*am-bd*.6)*bc*(.9+random()*.2))::int);
   db:=greatest(1,round((ba*bm-ad*.6)*ac*(.9+random()*.2))::int);
   ah:=greatest(0,ah-db); bh:=greatest(0,bh-da);
   logs:=logs||jsonb_build_array(jsonb_build_object('turn',r,'damage',da,'received',db,'hp',ah,'opponent_hp',bh));
   exit when ah=0 or bh=0;
 end loop;
 res:=case when ah=0 and bh>0 then 'loss' when bh=0 and ah>0 then 'win' else 'draw' end;
 change_a:=case res when 'win' then 20 when 'loss' then -20 else 0 end; change_b:=-change_a;
 update public.nf_players set rating=greatest(0,rating+change_a),wins=wins+case when res='win' then 1 else 0 end,losses=losses+case when res='loss' then 1 else 0 end where id=u;
 update public.nf_players set rating=greatest(0,rating+change_b),wins=wins+case when res='loss' then 1 else 0 end,losses=losses+case when res='win' then 1 else 0 end where id=b.id;
 insert into public.nf_matches(challenger,defender,result) values(u,b.id,res) returning id into matchid;
 return jsonb_build_object('match_id',matchid,'result',res,'opponent',b.nickname,'rating',greatest(0,a.rating+change_a),'logs',logs);
end $$;
revoke all on function public.nf_register(text,text,text),public.nf_me(),public.nf_leaderboard(),public.nf_opponents(),public.nf_challenge(uuid) from public, anon;
grant execute on function public.nf_register(text,text,text),public.nf_me(),public.nf_leaderboard(),public.nf_opponents(),public.nf_challenge(uuid) to authenticated;
