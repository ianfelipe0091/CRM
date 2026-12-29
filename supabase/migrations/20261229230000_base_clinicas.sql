-- Base do sistema de clínicas: um banco só, várias clínicas.
-- Toda tabela leva clinica_id, e o RLS impede uma clínica de ver dados da outra.
-- As Edge Functions (WhatsApp, IA, lembretes) usam a service_role, que ignora o
-- RLS: nelas, o filtro por clinica_id é obrigação do código.
-- Tokens do WhatsApp e da IA NÃO ficam em tabelas: vão nos secrets das funções.

create extension if not exists btree_gist with schema extensions;

create schema if not exists privado;
revoke all on schema privado from public;
grant usage on schema privado to authenticated, service_role;

create type public.papel_membro as enum ('dono', 'recepcao', 'profissional');
create type public.status_agendamento as enum
  ('agendado', 'confirmado', 'concluido', 'cancelado', 'faltou');
create type public.origem_agendamento as enum ('whatsapp', 'painel');
create type public.autor_mensagem as enum ('paciente', 'ia', 'equipe');
create type public.status_lembrete as enum ('pendente', 'enviado', 'falhou', 'cancelado');

-- ---------------------------------------------------------------- clínicas

create table public.clinicas (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (length(trim(nome)) > 0),
  -- vira o subdomínio: <slug>.seudominio.com.br
  slug text not null unique
    check (slug ~ '^[a-z0-9]([a-z0-9-]{1,61}[a-z0-9])$'
           and slug not in ('www', 'app', 'api', 'admin', 'painel', 'mail')),
  telefone text,
  endereco text,
  fuso text not null default 'America/Sao_Paulo',
  -- identifica a clínica quando chega uma mensagem no webhook
  whatsapp_phone_number_id text unique,
  ativa boolean not null default true,
  criado_em timestamptz not null default now()
);

create table public.clinica_config (
  clinica_id uuid primary key references public.clinicas on delete cascade,
  layout text not null default 'padrao',
  logo_url text,
  cor_primaria text not null default '#0f766e' check (cor_primaria ~ '^#[0-9a-fA-F]{6}$'),
  cor_secundaria text not null default '#f0fdfa' check (cor_secundaria ~ '^#[0-9a-fA-F]{6}$'),
  ia_ativa boolean not null default true,
  ia_nome text not null default 'Assistente',
  ia_tom text not null default 'cordial e objetivo',
  ia_instrucoes text,
  lembrete_horas_antes int not null default 24 check (lembrete_horas_antes between 1 and 168)
);

create table public.membros (
  clinica_id uuid not null references public.clinicas on delete cascade,
  user_id uuid not null references auth.users on delete cascade,
  papel public.papel_membro not null default 'recepcao',
  criado_em timestamptz not null default now(),
  primary key (clinica_id, user_id)
);
create index on public.membros (user_id);

-- ---------------------------------------------------------------- agenda
-- As chaves (clinica_id, id) impedem ligar registros de clínicas diferentes.

create table public.profissionais (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null references public.clinicas on delete cascade,
  nome text not null,
  especialidade text,
  ativo boolean not null default true,
  criado_em timestamptz not null default now(),
  unique (clinica_id, id)
);

create table public.servicos (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null references public.clinicas on delete cascade,
  nome text not null,
  duracao_min int not null default 30 check (duracao_min between 5 and 600),
  preco numeric(10, 2) check (preco >= 0),
  ativo boolean not null default true,
  unique (clinica_id, id)
);

create table public.profissional_servicos (
  clinica_id uuid not null,
  profissional_id uuid not null,
  servico_id uuid not null,
  primary key (profissional_id, servico_id),
  foreign key (clinica_id, profissional_id)
    references public.profissionais (clinica_id, id) on delete cascade,
  foreign key (clinica_id, servico_id)
    references public.servicos (clinica_id, id) on delete cascade
);
create index on public.profissional_servicos (clinica_id, servico_id);

create table public.horarios_atendimento (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null,
  profissional_id uuid not null,
  dia_semana int not null check (dia_semana between 0 and 6), -- 0 = domingo
  inicio time not null,
  fim time not null,
  check (fim > inicio),
  foreign key (clinica_id, profissional_id)
    references public.profissionais (clinica_id, id) on delete cascade
);
create index on public.horarios_atendimento (clinica_id, profissional_id, dia_semana);

-- férias, feriados e folgas; sem profissional = clínica inteira fechada
create table public.bloqueios (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null references public.clinicas on delete cascade,
  profissional_id uuid,
  inicio timestamptz not null,
  fim timestamptz not null,
  motivo text,
  check (fim > inicio),
  foreign key (clinica_id, profissional_id)
    references public.profissionais (clinica_id, id) on delete cascade
);
create index on public.bloqueios (clinica_id, inicio);

-- Só o necessário para agendar. Nada de prontuário ou dado de saúde (LGPD).
create table public.pacientes (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null references public.clinicas on delete cascade,
  nome text,
  telefone text not null check (telefone ~ '^[1-9][0-9]{7,14}$'), -- 5511999999999
  aceita_lembretes boolean not null default true,
  criado_em timestamptz not null default now(),
  unique (clinica_id, id),
  unique (clinica_id, telefone)
);

create table public.agendamentos (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null references public.clinicas on delete cascade,
  paciente_id uuid not null,
  profissional_id uuid not null,
  servico_id uuid not null,
  inicio timestamptz not null,
  fim timestamptz not null,
  status public.status_agendamento not null default 'agendado',
  origem public.origem_agendamento not null default 'painel',
  criado_em timestamptz not null default now(),
  check (fim > inicio),
  unique (clinica_id, id),
  foreign key (clinica_id, paciente_id) references public.pacientes (clinica_id, id),
  foreign key (clinica_id, profissional_id) references public.profissionais (clinica_id, id),
  foreign key (clinica_id, servico_id) references public.servicos (clinica_id, id),
  -- o próprio banco recusa dois pacientes no mesmo horário do profissional
  constraint sem_conflito_de_horario exclude using gist (
    profissional_id with =,
    tstzrange(inicio, fim) with &&
  ) where (status in ('agendado', 'confirmado'))
);
create index on public.agendamentos (clinica_id, inicio);
create index on public.agendamentos (clinica_id, paciente_id);

create table public.lembretes (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null,
  agendamento_id uuid not null,
  enviar_em timestamptz not null,
  status public.status_lembrete not null default 'pendente',
  enviado_em timestamptz,
  erro text,
  unique (agendamento_id, enviar_em),
  foreign key (clinica_id, agendamento_id)
    references public.agendamentos (clinica_id, id) on delete cascade
);
create index on public.lembretes (enviar_em) where status = 'pendente';
create index on public.lembretes (clinica_id);

-- ---------------------------------------------------------------- WhatsApp

create table public.conversas (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null,
  paciente_id uuid not null,
  ia_pausada boolean not null default false, -- true = a equipe assumiu
  ultima_mensagem_em timestamptz not null default now(),
  unique (clinica_id, id),
  unique (clinica_id, paciente_id),
  foreign key (clinica_id, paciente_id)
    references public.pacientes (clinica_id, id) on delete cascade
);
create index on public.conversas (clinica_id, ultima_mensagem_em desc);

create table public.mensagens (
  id uuid primary key default gen_random_uuid(),
  clinica_id uuid not null,
  conversa_id uuid not null,
  autor public.autor_mensagem not null,
  texto text not null,
  -- a Meta reenvia webhooks; o unique evita responder duas vezes
  whatsapp_message_id text unique,
  criado_em timestamptz not null default now(),
  foreign key (clinica_id, conversa_id)
    references public.conversas (clinica_id, id) on delete cascade
);
create index on public.mensagens (clinica_id, conversa_id, criado_em);

-- ---------------------------------------------------------------- isolamento

create function privado.minhas_clinicas()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select m.clinica_id
  from public.membros m
  join public.clinicas c on c.id = m.clinica_id and c.ativa
  where m.user_id = (select auth.uid())
$$;

create function privado.clinicas_que_sou_dono()
returns setof uuid language sql stable security definer set search_path = '' as $$
  select m.clinica_id
  from public.membros m
  join public.clinicas c on c.id = m.clinica_id and c.ativa
  where m.user_id = (select auth.uid()) and m.papel = 'dono'
$$;

revoke all on all functions in schema privado from public;
grant execute on all functions in schema privado to authenticated, service_role;

do $$
declare t text;
begin
  foreach t in array array[
    'clinicas', 'clinica_config', 'membros', 'profissionais', 'servicos',
    'profissional_servicos', 'horarios_atendimento', 'bloqueios', 'pacientes',
    'agendamentos', 'lembretes', 'conversas', 'mensagens'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;

  -- todo membro lê os dados da própria clínica
  foreach t in array array[
    'clinica_config', 'membros', 'profissionais', 'servicos',
    'profissional_servicos', 'horarios_atendimento', 'bloqueios', 'pacientes',
    'agendamentos', 'lembretes', 'conversas', 'mensagens'
  ] loop
    execute format(
      'create policy ver on public.%I for select to authenticated
         using (clinica_id in (select privado.minhas_clinicas()))', t);
  end loop;

  -- dia a dia: qualquer membro da equipe edita
  foreach t in array array['bloqueios', 'pacientes', 'agendamentos'] loop
    execute format('grant insert, update, delete on public.%I to authenticated', t);
    execute format(
      'create policy criar on public.%I for insert to authenticated
         with check (clinica_id in (select privado.minhas_clinicas()))', t);
    execute format(
      'create policy editar on public.%I for update to authenticated
         using (clinica_id in (select privado.minhas_clinicas()))
         with check (clinica_id in (select privado.minhas_clinicas()))', t);
    execute format(
      'create policy apagar on public.%I for delete to authenticated
         using (clinica_id in (select privado.minhas_clinicas()))', t);
  end loop;

  -- cadastros: só o dono edita
  foreach t in array array[
    'profissionais', 'servicos', 'profissional_servicos', 'horarios_atendimento'
  ] loop
    execute format('grant insert, update, delete on public.%I to authenticated', t);
    execute format(
      'create policy criar on public.%I for insert to authenticated
         with check (clinica_id in (select privado.clinicas_que_sou_dono()))', t);
    execute format(
      'create policy editar on public.%I for update to authenticated
         using (clinica_id in (select privado.clinicas_que_sou_dono()))
         with check (clinica_id in (select privado.clinicas_que_sou_dono()))', t);
    execute format(
      'create policy apagar on public.%I for delete to authenticated
         using (clinica_id in (select privado.clinicas_que_sou_dono()))', t);
  end loop;
end $$;

-- Clínica nova, slug, número do WhatsApp e "ativa" só mudam pela service_role
-- (você, que vende o sistema). O dono edita apenas os dados de contato.
create policy ver on public.clinicas for select to authenticated
  using (id in (select privado.minhas_clinicas()));
create policy editar on public.clinicas for update to authenticated
  using (id in (select privado.clinicas_que_sou_dono()))
  with check (id in (select privado.clinicas_que_sou_dono()));
grant update (nome, telefone, endereco) on public.clinicas to authenticated;

create policy editar on public.clinica_config for update to authenticated
  using (clinica_id in (select privado.clinicas_que_sou_dono()))
  with check (clinica_id in (select privado.clinicas_que_sou_dono()));
grant update (layout, logo_url, cor_primaria, cor_secundaria, ia_ativa, ia_nome,
              ia_tom, ia_instrucoes, lembrete_horas_antes)
  on public.clinica_config to authenticated;

-- O dono gerencia a equipe, mas não mexe no próprio acesso: a clínica nunca
-- fica sem dono por engano. Entrada de membros é por convite (service_role).
create policy editar on public.membros for update to authenticated
  using (clinica_id in (select privado.clinicas_que_sou_dono())
         and user_id <> (select auth.uid()))
  with check (clinica_id in (select privado.clinicas_que_sou_dono()));
create policy apagar on public.membros for delete to authenticated
  using (clinica_id in (select privado.clinicas_que_sou_dono())
         and user_id <> (select auth.uid()));
grant update (papel), delete on public.membros to authenticated;

-- A equipe só pausa ou retoma a IA; mensagens entram pelas Edge Functions.
create policy editar on public.conversas for update to authenticated
  using (clinica_id in (select privado.minhas_clinicas()))
  with check (clinica_id in (select privado.minhas_clinicas()));
grant update (ia_pausada) on public.conversas to authenticated;

-- ---------------------------------------------------------------- visual

-- Tela de login do subdomínio: só nome e aparência, sem precisar de login.
create function public.visual_da_clinica(p_slug text)
returns table (nome text, layout text, logo_url text, cor_primaria text, cor_secundaria text)
language sql stable security definer set search_path = '' as $$
  select c.nome, g.layout, g.logo_url, g.cor_primaria, g.cor_secundaria
  from public.clinicas c
  join public.clinica_config g on g.clinica_id = c.id
  where c.slug = lower(p_slug) and c.ativa
$$;
revoke all on function public.visual_da_clinica(text) from public;
grant execute on function public.visual_da_clinica(text) to anon, authenticated, service_role;

-- Toda clínica nova já nasce com a configuração padrão.
create function privado.criar_config_padrao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.clinica_config (clinica_id) values (new.id);
  return new;
end $$;
revoke all on function privado.criar_config_padrao() from public;

create trigger clinica_nova after insert on public.clinicas
  for each row execute function privado.criar_config_padrao();
