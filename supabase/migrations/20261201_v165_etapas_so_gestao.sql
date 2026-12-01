-- v165: colunas do funil — leitura para usuários do CRM; criar/editar/apagar só admin e gestor.
-- Antes: política acesso_total (qualquer um, até sem login, criava/apagava colunas).
drop policy if exists acesso_total on public.crm_etapas;
create policy crm_etapas_select on public.crm_etapas for select to authenticated
  using ((select public.crm_papel()) is not null);
create policy crm_etapas_insert on public.crm_etapas for insert to authenticated
  with check ((select public.crm_papel()) in ('admin','gestor_comercial'));
create policy crm_etapas_update on public.crm_etapas for update to authenticated
  using ((select public.crm_papel()) in ('admin','gestor_comercial'))
  with check ((select public.crm_papel()) in ('admin','gestor_comercial'));
create policy crm_etapas_delete on public.crm_etapas for delete to authenticated
  using ((select public.crm_papel()) in ('admin','gestor_comercial'));
