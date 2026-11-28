-- v159 (aplicado): crm_etapas.visivel aceita 'vendedor' (Vendedor assumido)
alter table public.crm_etapas drop constraint if exists crm_etapas_visivel_chk;
alter table public.crm_etapas add constraint crm_etapas_visivel_chk check (visivel in ('todos','gestao','vendedor'));
