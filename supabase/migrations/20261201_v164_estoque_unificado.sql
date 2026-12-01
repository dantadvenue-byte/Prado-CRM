-- v164 — Estoque unificado CRM ↔ Analytics
-- Fonte única: crm_cat_variacoes × crm_cat_estoque (variação × cidade) + crm_cat_movimentos.
-- A tabela `estoque` do Analytics vira ESPELHO automático para os produtos "gerenciados"
-- (produto com ≥1 variação no CRM e com a unificação ativa).
-- Tudo entra por uma porta só: _est_aplicar (chamada pelas RPCs estoque_aplicar e
-- crm_venda_estoque_registrar). Produtos ainda não convertidos ("legado") continuam com a
-- linha própria em `estoque`, mas também só mudam pela RPC (sem regravar a tabela inteira).
--
-- CHAVE DE ATIVAÇÃO (crm_cat_config):
--   estoque_unificado        = true            → vale para todos os produtos (virada)
--   estoque_unificado_teste  = ["<produto_id>"] → só esses produtos (fase de teste)
-- Com as duas desligadas, nada muda no comportamento atual.

-- 1) Motivos novos de movimento
alter table public.crm_cat_movimentos drop constraint if exists crm_cat_movimentos_motivo_check;
alter table public.crm_cat_movimentos add constraint crm_cat_movimentos_motivo_check
  check (motivo = any (array['entrada','ajuste','venda','venda_analytics','devolucao','migracao','saida','estorno']));

-- 2) Utilitários
create or replace function public._est_norm(t text) returns text
language sql immutable set search_path = public, pg_temp as $$
  select lower(translate(btrim(coalesce(t,'')),
    'ÁÀÂÃÄÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇáàâãäéèêëíìîïóòôõöúùûüç',
    'AAAAAEEEEIIIIOOOOOUUUUCaaaaaeeeeiiiiooooouuuuc'))
$$;

create or replace function public._est_ativo(p_prod text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select valor = 'true'::jsonb from public.crm_cat_config where chave = 'estoque_unificado'), false)
      or coalesce((select jsonb_typeof(valor) = 'array' and valor ? p_prod
                     from public.crm_cat_config where chave = 'estoque_unificado_teste'), false)
$$;

-- Cidade (crm_cidades.id) da loja do produto. produtos.dados.loja guarda o id da loja
-- (às vezes o nome); lojas.dados.cidade guarda o nome da cidade.
create or replace function public._est_cidade_loja(p_prod text) returns bigint
language sql stable security definer set search_path = public, pg_temp as $$
  select c.id
    from public.produtos p
    join public.lojas l
      on l.id::text = p.dados->>'loja'
      or (public._est_norm(l.dados->>'nome') <> '' and public._est_norm(l.dados->>'nome') = public._est_norm(p.dados->>'loja'))
    join public.crm_cidades c
      on public._est_norm(c.nome) = public._est_norm(l.dados->>'cidade')
      or exists (select 1 from unnest(c.apelidos) a where public._est_norm(a) = public._est_norm(l.dados->>'cidade'))
   where p.id::text = p_prod and public._est_norm(l.dados->>'cidade') <> ''
   order by (l.id::text = p.dados->>'loja') desc
   limit 1
$$;

-- Nome de cada variação como aparece no Analytics (chave de "cores").
create or replace function public._est_var_chaves(p_prod text)
returns table(variacao_id bigint, chave text)
language sql stable security definer set search_path = public, pg_temp as $$
  select id,
         case when row_number() over (partition by lower(base) order by ordem, id) > 1
              then base || ' #' || id else base end
    from (select id, ordem,
                 coalesce(nullif(btrim(cor_nome),''), nullif(btrim(modelo),''), 'Sem cor') base
            from public.crm_cat_variacoes where produto_rowid = p_prod) x
$$;

-- 3) Espelho: reconstrói a linha de `estoque` do produto a partir do CRM
create or replace function public._est_espelho(p_prod text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_old jsonb; v_cores jsonb; v_total int; v_por jsonb; v_hist jsonb; v_legado jsonb; v_n int;
begin
  if p_prod is null or not public._est_ativo(p_prod) then return; end if;
  select count(*) into v_n from public.crm_cat_variacoes where produto_rowid = p_prod;
  if v_n = 0 then return; end if;

  select dados into v_old from public.estoque where id = p_prod;
  v_legado := coalesce(v_old->'historico_legado',
                case when coalesce((v_old->>'gerenciado')::boolean, false) then '[]'::jsonb
                     else coalesce(v_old->'historico', '[]'::jsonb) end);

  select coalesce(jsonb_object_agg(s.chave, jsonb_build_object(
            'quantidade', s.q, 'hex', coalesce(s.cor_hex, '#94a3b8'),
            'variacao_id', s.variacao_id, 'por_cidade', s.pc, 'historico', '[]'::jsonb)), '{}'::jsonb),
         coalesce(sum(s.q), 0)::int
    into v_cores, v_total
    from (select k.variacao_id, k.chave, v.cor_hex,
                 coalesce(sum(e.quantidade), 0)::int q,
                 coalesce(jsonb_agg(jsonb_build_object('cidade_id', c.id, 'cidade', c.nome, 'quantidade', e.quantidade)
                                    order by c.ordem) filter (where c.id is not null), '[]'::jsonb) pc
            from public._est_var_chaves(p_prod) k
            join public.crm_cat_variacoes v on v.id = k.variacao_id
            left join public.crm_cat_estoque e on e.variacao_id = k.variacao_id
            left join public.crm_cidades c on c.id = e.cidade_id
           group by 1, 2, 3) s;

  -- Uma variação só e sem cor → o Analytics mostra como produto sem cor.
  if v_n = 1 and exists (select 1 from public._est_var_chaves(p_prod) where chave = 'Sem cor') then
    v_cores := '{}'::jsonb;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('cidade_id', c.id, 'cidade', c.nome, 'quantidade', x.q) order by c.ordem), '[]'::jsonb)
    into v_por
    from (select e.cidade_id, sum(e.quantidade)::int q
            from public.crm_cat_estoque e join public.crm_cat_variacoes v on v.id = e.variacao_id
           where v.produto_rowid = p_prod group by 1) x
    join public.crm_cidades c on c.id = x.cidade_id;

  select v_legado || coalesce(jsonb_agg(h.item order by h.quando), '[]'::jsonb)
    into v_hist
    from (select m.quando,
                 jsonb_build_object(
                   'data', to_char(m.quando at time zone 'America/Belem', 'DD/MM/YYYY'),
                   'tipo', case when m.delta >= 0 then 'entrada' else 'saida' end,
                   'qtd', abs(m.delta), 'obs', coalesce(m.obs, m.motivo), 'motivo', m.motivo,
                   'cor', k.chave, 'cidade', c.nome, 'mov_id', m.id) item
            from public.crm_cat_movimentos m
            join public._est_var_chaves(p_prod) k on k.variacao_id = m.variacao_id
            left join public.crm_cidades c on c.id = m.cidade_id
           order by m.quando desc limit 300) h;

  perform set_config('prado.est_espelho', '1', true);
  insert into public.estoque (id, dados, atualizado_em)
  values (p_prod, jsonb_build_object('quantidade', v_total, 'cores', v_cores, 'por_cidade', v_por,
                                     'gerenciado', true, 'historico', v_hist, 'historico_legado', v_legado), now())
  on conflict (id) do update set dados = excluded.dados, atualizado_em = now();
  perform set_config('prado.est_espelho', '', true);
end $$;

-- 4) Porta única de movimento (interna, sem checagem de papel)
-- p = {produto_id, cor?, cidade_id?, delta, motivo?, obs?, venda_ref?, hex?}
create or replace function public._est_aplicar(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_prod  text   := nullif(btrim(p->>'produto_id'), '');
  v_cor   text   := nullif(btrim(p->>'cor'), '');
  v_cid   bigint := nullif(p->>'cidade_id', '')::bigint;
  v_delta int    := coalesce(nullif(p->>'delta', '')::int, 0);
  v_mot   text   := nullif(btrim(p->>'motivo'), '');
  v_obs   text   := nullif(btrim(coalesce(p->>'obs', '')), '');
  v_ref   text   := nullif(p->>'venda_ref', '');
  v_hex   text   := case when p->>'hex' ~ '^#[0-9a-fA-F]{6}$' then p->>'hex' end;
  v_nome text; v_nvar int; v_var bigint; v_antes int; v_depois int; v_cidnome text;
  v_leg jsonb; v_q int; v_tot int; v_legado boolean;
begin
  if v_prod is null then raise exception 'produto_obrigatorio'; end if;
  if v_delta = 0 then return jsonb_build_object('ok', true, 'noop', true, 'produto_id', v_prod); end if;
  v_mot := coalesce(v_mot, case when v_delta > 0 then 'entrada' else 'saida' end);
  if v_mot not in ('entrada','saida','ajuste','venda','venda_analytics','devolucao','estorno') then
    raise exception 'motivo_invalido: %', v_mot;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('estoque|' || v_prod, 0));

  select dados->>'nome' into v_nome from public.produtos where id::text = v_prod;
  v_nome := coalesce(v_nome, 'Produto ' || v_prod);
  select count(*) into v_nvar from public.crm_cat_variacoes where produto_rowid = v_prod;

  -- LEGADO: unificação desligada para o produto, ou produto antigo ainda sem variação no CRM,
  -- ou produto novo cuja loja não tem cidade no CRM.
  v_legado := not public._est_ativo(v_prod)
              or (v_nvar = 0 and exists (select 1 from public.estoque where id = v_prod))
              or (v_nvar = 0 and coalesce(v_cid, public._est_cidade_loja(v_prod)) is null);
  if v_legado then
    select dados into v_leg from public.estoque where id = v_prod for update;
    v_leg := coalesce(v_leg, jsonb_build_object('quantidade', 0, 'historico', '[]'::jsonb));
    if v_cor is not null and (v_leg->'cores') ? v_cor then
      v_q := coalesce((v_leg->'cores'->v_cor->>'quantidade')::int, 0) + v_delta;
      if v_q < 0 then raise exception 'estoque_insuficiente: % (%): disponível %', v_nome, v_cor, v_q - v_delta; end if;
      v_leg := jsonb_set(v_leg, array['cores', v_cor, 'quantidade'], to_jsonb(v_q));
      select coalesce(sum((value->>'quantidade')::int), 0) into v_tot from jsonb_each(v_leg->'cores');
      v_leg := jsonb_set(v_leg, '{quantidade}', to_jsonb(v_tot));
    elsif v_cor is not null and v_delta > 0 then
      v_leg := jsonb_set(v_leg, '{cores}', coalesce(v_leg->'cores', '{}'::jsonb)
                 || jsonb_build_object(v_cor, jsonb_build_object('quantidade', v_delta, 'hex', coalesce(v_hex, '#94a3b8'), 'historico', '[]'::jsonb)));
      select coalesce(sum((value->>'quantidade')::int), 0) into v_tot from jsonb_each(v_leg->'cores');
      v_leg := jsonb_set(v_leg, '{quantidade}', to_jsonb(v_tot));
    else
      v_q := coalesce((v_leg->>'quantidade')::int, 0) + v_delta;
      if v_q < 0 then raise exception 'estoque_insuficiente: %: disponível %', v_nome, v_q - v_delta; end if;
      v_leg := jsonb_set(v_leg, '{quantidade}', to_jsonb(v_q));
    end if;
    v_leg := jsonb_set(v_leg, '{historico}', coalesce(v_leg->'historico', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
               'data', to_char(now() at time zone 'America/Belem', 'DD/MM/YYYY'),
               'tipo', case when v_delta >= 0 then 'entrada' else 'saida' end,
               'qtd', abs(v_delta), 'obs', coalesce(v_obs, v_mot), 'cor', v_cor)));
    insert into public.estoque (id, dados, atualizado_em) values (v_prod, v_leg, now())
      on conflict (id) do update set dados = excluded.dados, atualizado_em = now();
    return jsonb_build_object('ok', true, 'legado', true, 'produto_id', v_prod,
                              'quantidade', (v_leg->>'quantidade')::int);
  end if;

  -- GERENCIADO: resolve a variação pela "cor" (chave do espelho)
  if v_cor is null then
    select k.variacao_id into v_var from public._est_var_chaves(v_prod) k where k.chave = 'Sem cor' limit 1;
    if v_var is null and v_nvar = 1 then
      select id into v_var from public.crm_cat_variacoes where produto_rowid = v_prod;
    end if;
    if v_var is null and v_nvar > 1 and nullif(p->>'variacao_id', '') is null then
      raise exception 'escolha_a_cor: % tem mais de uma variação', v_nome;
    end if;
  else
    select k.variacao_id into v_var from public._est_var_chaves(v_prod) k where lower(k.chave) = lower(v_cor) limit 1;
  end if;
  -- variação informada pelo id (venda do CRM): prevalece, se for deste produto
  if nullif(p->>'variacao_id', '') is not null then
    select id into v_var from public.crm_cat_variacoes where id = (p->>'variacao_id')::bigint and produto_rowid = v_prod;
    if v_var is null then raise exception 'variacao_inexistente: % (id %)', v_nome, p->>'variacao_id'; end if;
  end if;
  if v_var is null then
    if v_delta < 0 then raise exception 'variacao_inexistente: % (%)', v_nome, coalesce(v_cor, 'Sem cor'); end if;
    insert into public.crm_cat_variacoes (produto_rowid, cor_nome, cor_hex, ordem)
      values (v_prod, v_cor, v_hex, v_nvar) returning id into v_var;
  end if;

  -- Cidade
  if v_cid is null then
    if v_delta < 0 then
      select cidade_id into v_cid from public.crm_cat_estoque
       where variacao_id = v_var and quantidade >= -v_delta order by quantidade desc limit 1;
      if v_cid is null then
        select cidade_id into v_cid from public.crm_cat_estoque where variacao_id = v_var order by quantidade desc limit 1;
      end if;
    else
      v_cid := public._est_cidade_loja(v_prod);
      if v_cid is null then
        select e.cidade_id into v_cid from public.crm_cat_estoque e
          join public.crm_cat_variacoes v on v.id = e.variacao_id
         where v.produto_rowid = v_prod order by e.quantidade desc limit 1;
      end if;
    end if;
  end if;
  if v_cid is null then raise exception 'cidade_obrigatoria: %', v_nome; end if;
  select nome into v_cidnome from public.crm_cidades where id = v_cid;
  if v_cidnome is null then raise exception 'cidade_inexistente: %', v_cid; end if;

  select quantidade into v_antes from public.crm_cat_estoque where variacao_id = v_var and cidade_id = v_cid;
  v_antes := coalesce(v_antes, 0);
  v_depois := v_antes + v_delta;
  if v_depois < 0 then
    raise exception 'estoque_insuficiente: % (%) em %: disponível %', v_nome, coalesce(v_cor, 'sem cor'), v_cidnome, v_antes;
  end if;
  insert into public.crm_cat_estoque (variacao_id, cidade_id, quantidade, atualizado_em, atualizado_por)
    values (v_var, v_cid, v_depois, now(), auth.uid())
    on conflict (variacao_id, cidade_id) do update
      set quantidade = excluded.quantidade, atualizado_em = now(), atualizado_por = auth.uid();
  insert into public.crm_cat_movimentos (variacao_id, cidade_id, delta, saldo_apos, motivo, obs, venda_ref)
    values (v_var, v_cid, v_delta, v_depois, v_mot, v_obs, v_ref);
  return jsonb_build_object('ok', true, 'produto_id', v_prod, 'variacao_id', v_var, 'cidade_id', v_cid,
                            'cidade', v_cidnome, 'antes', v_antes, 'depois', v_depois);
end $$;

-- 5) RPCs públicas
create or replace function public.estoque_aplicar(p_itens jsonb) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_res jsonb := '[]'::jsonb; it jsonb; v_papel text := public.crm_papel();
begin
  if v_papel is null or v_papel not in ('admin','gestor_comercial') then raise exception 'sem_permissao'; end if;
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'itens_invalidos'; end if;
  for it in select value from jsonb_array_elements(p_itens) loop
    v_res := v_res || jsonb_build_array(public._est_aplicar(it));
  end loop;
  return jsonb_build_object('ok', true, 'itens', v_res);
end $$;

-- Venda feita no CRM: grava em `vendas` (formato do Analytics), baixa o estoque, e deixa
-- marcada para o Analytics lançar no caixa (pendenteFinanceiro).
create or replace function public.crm_venda_estoque_registrar(p_venda jsonb, p_cor text default null, p_cidade bigint default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_papel text := public.crm_papel(); v_id bigint; v_qtd int; v_res jsonb; v_prod text;
begin
  if v_papel is null or v_papel not in ('admin','gestor_comercial') then raise exception 'sem_permissao'; end if;
  v_prod := nullif(btrim(p_venda->>'produtoId'), '');
  if v_prod is null or not exists (select 1 from public.produtos where id::text = v_prod) then raise exception 'produto_inexistente'; end if;
  v_qtd := coalesce(nullif(p_venda->>'quantidade', '')::int, 0);
  if v_qtd <= 0 then raise exception 'quantidade_invalida'; end if;
  v_id := coalesce(nullif(p_venda->>'id', '')::bigint, (extract(epoch from clock_timestamp()) * 1000)::bigint);
  if exists (select 1 from public.vendas where id = v_id) then raise exception 'venda_duplicada'; end if;

  v_res := public._est_aplicar(jsonb_build_object('produto_id', v_prod, 'cor', p_cor, 'cidade_id', p_cidade,
             'delta', -v_qtd, 'motivo', 'venda', 'obs', 'Venda pelo CRM', 'venda_ref', v_id::text,
             'variacao_id', p_venda->>'variacaoId'));

  insert into public.vendas (id, dados, atualizado_em)
  values (v_id, p_venda || jsonb_build_object('id', v_id, 'origem', 'crm', 'pendenteFinanceiro', true,
                  'cor', coalesce(p_cor, (select k.chave from public._est_var_chaves(v_prod) k where k.variacao_id = nullif(v_res->>'variacao_id','')::bigint), p_venda->>'cor'), 'cidadeId', v_res->'cidade_id', 'cidade', v_res->'cidade',
                  'variacaoId', v_res->'variacao_id', 'criadoPor', auth.uid()), now());
  return jsonb_build_object('ok', true, 'id', v_id, 'estoque', v_res);
end $$;

-- O Analytics "pega" a venda do CRM para lançar no caixa (só um aparelho consegue).
create or replace function public.venda_financeiro_claim(p_id bigint) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_papel text := public.crm_papel();
begin
  if v_papel is null or v_papel not in ('admin','gestor_comercial') then raise exception 'sem_permissao'; end if;
  update public.vendas
     set dados = (dados - 'pendenteFinanceiro') || jsonb_build_object('financeiroEm', now()), atualizado_em = now()
   where id = p_id and dados->>'pendenteFinanceiro' = 'true';
  return found;
end $$;

revoke all on function public._est_aplicar(jsonb) from public, anon, authenticated;
revoke all on function public._est_espelho(text) from public, anon, authenticated;
revoke all on function public.estoque_aplicar(jsonb) from public, anon;
revoke all on function public.crm_venda_estoque_registrar(jsonb, text, bigint) from public, anon;
revoke all on function public.venda_financeiro_claim(bigint) from public, anon;
grant execute on function public.estoque_aplicar(jsonb) to authenticated;
grant execute on function public.crm_venda_estoque_registrar(jsonb, text, bigint) to authenticated;
grant execute on function public.venda_financeiro_claim(bigint) to authenticated;

-- 6) Gatilhos do espelho
create or replace function public._est_trg_cat_estoque() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_prod text;
begin
  select produto_rowid into v_prod from public.crm_cat_variacoes
   where id = case when tg_op = 'DELETE' then old.variacao_id else new.variacao_id end;
  perform public._est_espelho(v_prod);
  return null;
end $$;

create or replace function public._est_trg_variacao() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_leg jsonb; v_cid bigint; v_q int;
begin
  -- 1ª variação de um produto que já tinha estoque no Analytics: leva o saldo para a cidade da loja.
  if tg_op = 'INSERT' and public._est_ativo(new.produto_rowid)
     and not exists (select 1 from public.crm_cat_variacoes where produto_rowid = new.produto_rowid and id <> new.id) then
    select dados into v_leg from public.estoque where id = new.produto_rowid;
    if v_leg is not null and not coalesce((v_leg->>'gerenciado')::boolean, false) then
      v_q := coalesce((v_leg->>'quantidade')::int, 0);
      v_cid := public._est_cidade_loja(new.produto_rowid);
      if v_q > 0 and v_cid is not null then
        insert into public.crm_cat_estoque (variacao_id, cidade_id, quantidade, atualizado_em)
          values (new.id, v_cid, v_q, now()) on conflict do nothing;
        insert into public.crm_cat_movimentos (variacao_id, cidade_id, delta, saldo_apos, motivo, obs)
          values (new.id, v_cid, v_q, v_q, 'migracao', 'Saldo do Analytics');
      end if;
    end if;
  end if;
  if tg_op = 'DELETE' then
    perform public._est_espelho(old.produto_rowid);
  else
    perform public._est_espelho(new.produto_rowid);
    if tg_op = 'UPDATE' and old.produto_rowid is distinct from new.produto_rowid then
      perform public._est_espelho(old.produto_rowid);
    end if;
  end if;
  return null;
end $$;

-- Proteção: com a unificação ligada, o app não grava `estoque` direto (só pelas funções acima).
create or replace function public._est_flag_global() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select valor = 'true'::jsonb from public.crm_cat_config where chave = 'estoque_unificado'), false)
$$;

-- SECURITY INVOKER de propósito: current_user = quem gravou. Dentro das funções acima
-- (security definer) é o dono (postgres) e passa; gravação direta do app é 'authenticated'.
create or replace function public._est_trg_protege() returns trigger
language plpgsql set search_path = public, pg_temp as $$
begin
  if coalesce(current_setting('prado.est_espelho', true), '') = '1' then return new; end if;
  if current_user not in ('authenticated', 'anon') then return new; end if;
  if public._est_flag_global() then
    raise exception 'ANALYTICS_DESATUALIZADO: o estoque agora é unificado com o CRM. Recarregue a página do Analytics (Ctrl+Shift+R).';
  end if;
  if public._est_ativo(new.id) then
    if tg_op = 'UPDATE' then return old; end if;
    return null;
  end if;
  return new;
end $$;

drop trigger if exists trg_est_cat_estoque on public.crm_cat_estoque;
create trigger trg_est_cat_estoque after insert or update or delete on public.crm_cat_estoque
  for each row execute function public._est_trg_cat_estoque();
drop trigger if exists trg_est_cat_mov on public.crm_cat_movimentos;
create trigger trg_est_cat_mov after insert on public.crm_cat_movimentos
  for each row execute function public._est_trg_cat_estoque();
drop trigger if exists trg_est_variacao on public.crm_cat_variacoes;
create trigger trg_est_variacao after insert or update or delete on public.crm_cat_variacoes
  for each row execute function public._est_trg_variacao();
drop trigger if exists trg_est_protege on public.estoque;
create trigger trg_est_protege before insert or update on public.estoque
  for each row execute function public._est_trg_protege();

-- 7) Tempo real (tabelas pequenas)
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='estoque') then
    alter publication supabase_realtime add table public.estoque; end if;
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='crm_cat_estoque') then
    alter publication supabase_realtime add table public.crm_cat_estoque; end if;
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and tablename='crm_cat_variacoes') then
    alter publication supabase_realtime add table public.crm_cat_variacoes; end if;
end $$;
