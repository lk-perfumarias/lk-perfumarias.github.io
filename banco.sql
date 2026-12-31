-- =====================================================================
-- LK Perfumarias: banco do aplicativo (Supabase)
-- Cole no SQL Editor e execute. Pode ser executado de novo sem perder dados.
--
-- Segurança: as tabelas ficam fechadas para acesso direto. O aplicativo só
-- usa as funções abaixo, que conferem quem está logado e o que pode ver.
-- =====================================================================
begin;

create table if not exists public.perfis(
  id uuid primary key references auth.users(id) on delete cascade,
  nome text not null default 'Usuário' check (length(nome) between 1 and 80),
  papel text not null default 'vendas' check (papel in ('admin','vendas')),
  ativo boolean not null default false,
  criado timestamptz not null default now()
);

create sequence if not exists public.registros_v;
create table if not exists public.registros(
  k text not null check (k in ('produtos','clientes','fornecedores','vendas','pedidos','movs','lanc','cupons','cfg')),
  id text not null check (length(id) between 1 and 80),
  j jsonb,                                   -- nulo = excluído
  v bigint not null,                         -- ordem das mudanças
  por uuid,
  em timestamptz not null default now(),
  primary key (k,id)
);
alter table public.registros add column if not exists ant jsonb;   -- conteúdo de antes da exclusão, para desfazer enganos
create index if not exists registros_ordem on public.registros(v);
create index if not exists registros_num on public.registros(((j->>'num'))) where k='vendas';

-- Lotes já gravados: se a internet cair no meio, o reenvio não baixa estoque duas vezes
create table if not exists public.lotes(id uuid primary key, por uuid not null, em timestamptz not null default now());

alter table public.perfis    enable row level security;
alter table public.registros enable row level security;
alter table public.lotes     enable row level security;
revoke all on public.perfis, public.registros, public.lotes from anon, authenticated;
revoke all on sequence public.registros_v from anon, authenticated;

-- Todo login novo ganha um perfil DESATIVADO, sem exceção: mesmo que alguém de fora
-- crie uma conta, não vê nem grava nada até o administrador liberar no aplicativo.
create or replace function public.novo_perfil() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.perfis(id) values(new.id) on conflict (id) do nothing;
  return new;
end $$;
alter table public.perfis alter column nome set default 'Novo usuário';
drop trigger if exists lk_novo_perfil on auth.users;
create trigger lk_novo_perfil after insert on auth.users for each row execute function public.novo_perfil();
insert into public.perfis(id) select id from auth.users on conflict do nothing;   -- logins já existentes

-- Define o administrador. Só funciona no SQL Editor do painel:
--   select public.tornar_admin('email-do-login', 'Nome');
create or replace function public.tornar_admin(email_login text, nome_exibido text) returns text
language plpgsql security definer set search_path = '' as $$
begin
  update public.perfis p set papel='admin', ativo=true, nome=nome_exibido from auth.users u where u.id=p.id and lower(u.email)=lower(btrim(email_login));
  return case when found then 'Administrador definido' else 'Nenhum login com este e-mail' end;
end $$;

-- Desfaz exclusões feitas por engano. Só funciona no SQL Editor do painel:
--   select public.desfazer_exclusoes(now() - interval '2 hours');
create or replace function public.desfazer_exclusoes(desde timestamptz) returns bigint
language plpgsql security definer set search_path = '' as $$
declare n bigint;
begin
  perform pg_advisory_xact_lock(77002);
  update public.registros set j=ant, ant=null, v=nextval('public.registros_v'), em=now() where j is null and ant is not null and em >= desde;
  get diagnostics n = row_count; return n;
end $$;

-- Papel de quem está chamando; nulo se não puder entrar
create or replace function public.meu_papel() returns text
language sql stable security definer set search_path = '' as $$
  select papel from public.perfis where id = auth.uid() and ativo $$;

create or replace function public.exige_papel() returns text
language plpgsql stable security definer set search_path = '' as $$
declare p text := public.meu_papel();
begin
  if p is null then raise exception 'sem_acesso' using errcode='42501'; end if;
  return p;
end $$;

create or replace function public.eu() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id',id,'nome',nome,'papel',papel,'ativo',ativo) from public.perfis where id=auth.uid() $$;

-- O que cada papel enxerga. Vendedor não recebe custo, despesas nem fornecedores.
create or replace function public.visivel(p text, k text, j jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case
    when j is null or p='admin' then j
    when k in ('fornecedores','movs') then null
    when k='lanc' and coalesce(j->>'tipo','')<>'r' then null
    when k='produtos' then j - 'custo'
    when k in ('vendas','pedidos') then j || jsonb_build_object('itens',
      coalesce((select jsonb_agg(i - 'custo' order by n) from jsonb_array_elements(case when jsonb_typeof(j->'itens')='array' then j->'itens' else '[]'::jsonb end) with ordinality t(i,n)),'[]'::jsonb))
    else j end $$;

-- Mudanças depois de um ponto, na ordem em que aconteceram
create or replace function public.puxar(desde bigint default 0)
returns table(k text, id text, j jsonb, v bigint)
language plpgsql stable security definer set search_path = '' as $$
declare p text := public.exige_papel();
begin
  return query select r.k, r.id, public.visivel(p,r.k,r.j), r.v from public.registros r where r.v > desde order by r.v limit 1000;
end $$;

-- Coloca em cada item o custo que está no cadastro (o vendedor não o conhece)
create or replace function public.com_custo(j jsonb) returns jsonb
language sql stable security definer set search_path = '' as $$
  select j || jsonb_build_object('itens', coalesce((
    select jsonb_agg((i - 'custo') || jsonb_build_object('custo', coalesce((select r.j->'custo' from public.registros r where r.k='produtos' and r.id=i->>'pid' and r.j is not null),'0'::jsonb)) order by n)
    from jsonb_array_elements(case when jsonb_typeof(j->'itens')='array' then j->'itens' else '[]'::jsonb end) with ordinality t(i,n)),'[]'::jsonb)) $$;

-- Grava um lote de mudanças: [{k,id,j,a,r,d}]. Em registro que já existia, a = só os
-- campos alterados e r = campos retirados: uma venda feita sem internet não desfaz o
-- preço mudado em outro aparelho. d = quanto o estoque (ou o uso do cupom) variou, para
-- que dois aparelhos vendendo ao mesmo tempo somem as baixas em vez de se apagarem.
create or replace function public.enviar(lote uuid, itens jsonb)
returns table(k text, id text, j jsonb)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  p text := public.exige_papel(); x jsonb; xk text; xi text; xj jsonb; xd numeric; at jsonb; ex boolean; nv jsonb; grava boolean; volta text[] := '{}'; novo boolean; f text;
begin
  if lote is null or jsonb_typeof(itens) <> 'array' or jsonb_array_length(itens) > 500 then raise exception 'lote_invalido' using errcode='22023'; end if;
  perform pg_advisory_xact_lock(77002);      -- uma gravação por vez: mantém a ordem de v
  insert into public.lotes(id,por) values(lote,auth.uid()) on conflict do nothing;
  novo := found;
  delete from public.lotes where em < now() - interval '400 days';
  for x in select e from jsonb_array_elements(itens) e loop
    xk := x->>'k'; xi := x->>'id'; xj := case when jsonb_typeof(x->'j')='object' then x->'j' end; xd := case when jsonb_typeof(x->'d')='number' then (x->>'d')::numeric end;
    if xk is null or xi is null then continue; end if;
    if not novo then volta := volta || (xk||'/'||xi); continue; end if;
    if pg_column_size(xj) > 200000 then raise exception 'registro_grande' using errcode='22023'; end if;
    select r.j into at from public.registros r where r.k=xk and r.id=xi; ex := found;
    nv := xj; grava := true; f := case xk when 'produtos' then 'estoque' when 'cupons' then 'usos' end;
    if xj is not null and jsonb_typeof(x->'a')='object' then
      if ex and at is null then grava := false;      -- excluído em outro aparelho: a exclusão vale
      elsif at is not null then
        nv := (at - coalesce((select array_agg(t) from jsonb_array_elements_text(case when jsonb_typeof(x->'r')='array' then x->'r' else '[]'::jsonb end) t),'{}'::text[])) || (x->'a');
        if xk='cfg' and jsonb_typeof(at->'_seq')='number' and jsonb_typeof(nv->'_seq')='number' then nv := nv || jsonb_build_object('_seq', greatest((at->>'_seq')::numeric,(nv->>'_seq')::numeric)); end if;
      end if;
    end if;
    if f is not null and at is not null and xj is not null and xd is not null and jsonb_typeof(at->f)='number' then
      nv := nv || jsonb_build_object(f, (at->>f)::numeric + xd);
    end if;
    if p <> 'admin' then
      case xk
        when 'produtos' then           -- só baixa de estoque
          if at is null or xj is null or xd is null or xd >= 0 or jsonb_typeof(at->'estoque') is distinct from 'number' then grava := false;
          else nv := at || jsonb_build_object('estoque', (at->>'estoque')::numeric + xd); end if;
        when 'vendas' then             -- só venda nova, em nome de quem está logado
          if ex or xj is null then grava := false; else nv := public.com_custo(nv) || jsonb_build_object('uid',auth.uid(),'status','ok'); end if;
        when 'lanc' then               -- só o recebimento de uma venda
          if ex or xj is null or xj->>'tipo' is distinct from 'r' or xj->>'ref' is null or not exists(select 1 from public.registros r where r.k='vendas' and r.id=xj->>'ref' and r.por=auth.uid() and r.j is not null) then grava := false; end if;
        when 'movs' then if ex or xj is null then grava := false; end if;
        when 'pedidos' then if nv is not null then nv := public.com_custo(nv); end if;
        when 'clientes' then if xj is null then grava := false; end if;
        when 'cupons' then             -- só conta mais um uso
          if at is null or xj is null then grava := false; else nv := at || jsonb_build_object('usos', coalesce((at->>'usos')::numeric,0) + greatest(1,least(coalesce(xd,1),200))); end if;
        else grava := false;
      end case;
    end if;
    if grava and xk='vendas' and not ex and nv is not null and exists(select 1 from public.registros r where r.k='vendas' and r.j->>'num' = nv->>'num') then
      nv := nv || jsonb_build_object('num', (select max((r.j->>'num')::numeric)+1 from public.registros r where r.k='vendas' and r.j->>'num' ~ '^\d{1,9}$'));
      volta := volta || (xk||'/'||xi);
    end if;
    if grava then
      insert into public.registros(k,id,j,v,por,em) values(xk,xi,nv,nextval('public.registros_v'),auth.uid(),now())
      on conflict (k,id) do update set j=excluded.j, v=excluded.v, por=excluded.por, em=excluded.em, ant=case when excluded.j is null then coalesce(public.registros.j,public.registros.ant) end;
    end if;
    if not grava or xk in ('produtos','cupons') then volta := volta || (xk||'/'||xi); end if;
  end loop;
  return query select r.k, r.id, public.visivel(p,r.k,r.j) from public.registros r where r.k||'/'||r.id = any(volta);
end $$;

-- Equipe
create or replace function public.equipe() returns table(id uuid, nome text, papel text, ativo boolean)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.exige_papel();
  return query select f.id, f.nome, f.papel, f.ativo from public.perfis f order by f.papel, f.criado;
end $$;

create or replace function public.editar_perfil(quem uuid, novo_nome text, novo_papel text, novo_ativo boolean) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if public.exige_papel() <> 'admin' then raise exception 'sem_acesso' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(77001);
  update public.perfis set nome=btrim(novo_nome), papel=novo_papel, ativo=novo_ativo where id=quem;
  if not exists(select 1 from public.perfis where papel='admin' and ativo) then raise exception 'precisa_admin' using errcode='22023'; end if;
end $$;

-- Só quem está logado pode chamar, e só estas funções
revoke all on function public.novo_perfil(), public.tornar_admin(text,text), public.desfazer_exclusoes(timestamptz), public.meu_papel(), public.exige_papel(), public.eu(), public.visivel(text,text,jsonb), public.puxar(bigint), public.com_custo(jsonb), public.enviar(uuid,jsonb), public.equipe(), public.editar_perfil(uuid,text,text,boolean) from public, anon, authenticated;
grant execute on function public.eu(), public.puxar(bigint), public.enviar(uuid,jsonb), public.equipe(), public.editar_perfil(uuid,text,text,boolean) to authenticated;
grant execute on function public.meu_papel() to authenticated;   -- usada na regra das fotos

-- Fotos dos produtos: qualquer um vê (vão para o catálogo), só o administrador envia
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('fotos','fotos',true,1048576,array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public=true, file_size_limit=1048576, allowed_mime_types=excluded.allowed_mime_types;
drop policy if exists lk_fotos_ver on storage.objects;
drop policy if exists lk_fotos_enviar on storage.objects;
drop policy if exists lk_fotos_apagar on storage.objects;
create policy lk_fotos_ver    on storage.objects for select to authenticated using (bucket_id='fotos' and public.meu_papel()='admin');
create policy lk_fotos_enviar on storage.objects for insert to authenticated with check (bucket_id='fotos' and public.meu_papel()='admin');
create policy lk_fotos_apagar on storage.objects for delete to authenticated using (bucket_id='fotos' and public.meu_papel()='admin');

commit;
notify pgrst, 'reload schema';
