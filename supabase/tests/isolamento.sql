-- Testes de isolamento. Rodam em uma transação e desfazem tudo no final.
begin;

create function pg_temp.espera_erro(cmd text, nome text) returns void language plpgsql as $$
begin
  begin
    execute cmd;
  exception when others then
    raise notice 'ok   - % (%)', nome, sqlstate;
    return;
  end;
  raise exception 'FALHOU - % : deveria ter sido recusado', nome;
end $$;

create function pg_temp.confere(cmd text, esperado bigint, nome text) returns void language plpgsql as $$
declare n bigint;
begin
  execute cmd into n;
  if n is distinct from esperado then
    raise exception 'FALHOU - % : esperado %, veio %', nome, esperado, n;
  end if;
  raise notice 'ok   - %', nome;
end $$;

create function pg_temp.afeta(cmd text, esperado bigint, nome text) returns void language plpgsql as $$
declare n bigint;
begin
  execute cmd;
  get diagnostics n = row_count;
  if n <> esperado then
    raise exception 'FALHOU - % : esperado % linhas, veio %', nome, esperado, n;
  end if;
  raise notice 'ok   - %', nome;
end $$;

insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'),  -- dono da A
  ('00000000-0000-0000-0000-0000000000a2'),  -- recepção da A
  ('00000000-0000-0000-0000-00000000000b');  -- dono da B
insert into public.clinicas (id, nome, slug) values
  ('a0000000-0000-0000-0000-000000000000', 'Teste A', 'teste-isolamento-a'),
  ('b0000000-0000-0000-0000-000000000000', 'Teste B', 'teste-isolamento-b');
insert into public.membros values
  ('a0000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-00000000000a', 'dono'),
  ('a0000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-0000000000a2', 'recepcao'),
  ('b0000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-00000000000b', 'dono');
insert into public.profissionais (id, clinica_id, nome) values
  ('a1000000-0000-0000-0000-000000000000', 'a0000000-0000-0000-0000-000000000000', 'Prof A'),
  ('b1000000-0000-0000-0000-000000000000', 'b0000000-0000-0000-0000-000000000000', 'Prof B');
insert into public.servicos (id, clinica_id, nome) values
  ('a2000000-0000-0000-0000-000000000000', 'a0000000-0000-0000-0000-000000000000', 'Consulta'),
  ('b2000000-0000-0000-0000-000000000000', 'b0000000-0000-0000-0000-000000000000', 'Consulta');
insert into public.pacientes (id, clinica_id, telefone) values
  ('a3000000-0000-0000-0000-000000000000', 'a0000000-0000-0000-0000-000000000000', '5511900000001'),
  ('b3000000-0000-0000-0000-000000000000', 'b0000000-0000-0000-0000-000000000000', '5511900000001');
insert into public.conversas (id, clinica_id, paciente_id) values
  ('a4000000-0000-0000-0000-000000000000', 'a0000000-0000-0000-0000-000000000000', 'a3000000-0000-0000-0000-000000000000'),
  ('b4000000-0000-0000-0000-000000000000', 'b0000000-0000-0000-0000-000000000000', 'b3000000-0000-0000-0000-000000000000');
insert into public.mensagens (clinica_id, conversa_id, autor, texto) values
  ('a0000000-0000-0000-0000-000000000000', 'a4000000-0000-0000-0000-000000000000', 'paciente', 'oi'),
  ('b0000000-0000-0000-0000-000000000000', 'b4000000-0000-0000-0000-000000000000', 'paciente', 'oi');
insert into public.agendamentos (clinica_id, paciente_id, profissional_id, servico_id, inicio, fim) values
  ('b0000000-0000-0000-0000-000000000000', 'b3000000-0000-0000-0000-000000000000',
   'b1000000-0000-0000-0000-000000000000', 'b2000000-0000-0000-0000-000000000000',
   '2030-01-07 12:00+00', '2030-01-07 12:30+00');

select pg_temp.confere('select count(*) from public.clinica_config where clinica_id::text ~ ''^[ab]0''', 2, 'clínica nova nasce com configuração');
select pg_temp.confere(
  'select count(*) from pg_class where relnamespace = ''public''::regnamespace and relkind = ''r'' and not relrowsecurity',
  0, 'toda tabela tem RLS ligado');
select pg_temp.espera_erro($$insert into public.agendamentos (clinica_id, paciente_id, profissional_id, servico_id, inicio, fim)
  values ('a0000000-0000-0000-0000-000000000000', 'b3000000-0000-0000-0000-000000000000',
          'a1000000-0000-0000-0000-000000000000', 'a2000000-0000-0000-0000-000000000000',
          '2030-01-07 12:00+00', '2030-01-07 12:30+00')$$, 'paciente da B não entra em agendamento da A, nem pela service_role');

-- visitante sem login
set local role anon;
select pg_temp.espera_erro('select * from public.clinicas', 'visitante não lê clínicas');
select pg_temp.espera_erro('select * from public.pacientes', 'visitante não lê pacientes');
select pg_temp.confere('select count(*) from public.visual_da_clinica(''teste-isolamento-a'')', 1, 'visitante carrega só o visual');
reset role;

-- dono da A
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', true);
set local role authenticated;
select pg_temp.confere('select count(*) from public.' || t, 1, 'dono da A vê só a linha da A em ' || t)
  from unnest(array['clinicas', 'clinica_config', 'profissionais', 'servicos', 'pacientes', 'conversas', 'mensagens']) t;
select pg_temp.confere('select count(*) from public.agendamentos', 0, 'dono da A não vê a agenda da B');
select pg_temp.confere('select count(*) from public.membros', 2, 'dono da A vê só a equipe da A');
select pg_temp.afeta($$update public.pacientes set nome = 'x' where id = 'b3000000-0000-0000-0000-000000000000'$$, 0, 'dono da A não edita paciente da B');
select pg_temp.afeta($$delete from public.agendamentos where clinica_id = 'b0000000-0000-0000-0000-000000000000'$$, 0, 'dono da A não apaga agenda da B');
select pg_temp.espera_erro($$insert into public.pacientes (clinica_id, telefone) values ('b0000000-0000-0000-0000-000000000000', '5511900000009')$$, 'dono da A não cria paciente na B');
select pg_temp.espera_erro($$update public.pacientes set clinica_id = 'b0000000-0000-0000-0000-000000000000', telefone = '5511900000008'$$, 'dono da A não move paciente para a B');
select pg_temp.espera_erro($$insert into public.membros values ('b0000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-00000000000a', 'dono')$$, 'dono da A não entra na B');
select pg_temp.espera_erro($$update public.clinicas set slug = 'outro-nome'$$, 'dono não troca o próprio subdomínio');
select pg_temp.afeta($$update public.clinica_config set cor_primaria = '#112233'$$, 1, 'dono muda as cores só da A');
select pg_temp.afeta($$update public.membros set papel = 'recepcao' where user_id = '00000000-0000-0000-0000-00000000000a'$$, 0, 'dono não rebaixa a si mesmo');
select pg_temp.espera_erro($$insert into public.mensagens (clinica_id, conversa_id, autor, texto) values ('a0000000-0000-0000-0000-000000000000', 'a4000000-0000-0000-0000-000000000000', 'ia', 'falsa')$$, 'painel não forja mensagem da IA');
reset role;

-- recepção da A
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-0000000000a2","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a2', true);
set local role authenticated;
select pg_temp.afeta($$insert into public.agendamentos (clinica_id, paciente_id, profissional_id, servico_id, inicio, fim)
  values ('a0000000-0000-0000-0000-000000000000', 'a3000000-0000-0000-0000-000000000000',
          'a1000000-0000-0000-0000-000000000000', 'a2000000-0000-0000-0000-000000000000',
          '2030-01-07 12:00+00', '2030-01-07 12:30+00')$$, 1, 'recepção agenda na A');
select pg_temp.espera_erro($$insert into public.agendamentos (clinica_id, paciente_id, profissional_id, servico_id, inicio, fim)
  values ('a0000000-0000-0000-0000-000000000000', 'a3000000-0000-0000-0000-000000000000',
          'a1000000-0000-0000-0000-000000000000', 'a2000000-0000-0000-0000-000000000000',
          '2030-01-07 12:15+00', '2030-01-07 12:45+00')$$, 'horário duplicado é recusado');
select pg_temp.afeta($$update public.agendamentos set status = 'cancelado'$$, 1, 'recepção cancela só o da A');
select pg_temp.afeta($$insert into public.agendamentos (clinica_id, paciente_id, profissional_id, servico_id, inicio, fim)
  values ('a0000000-0000-0000-0000-000000000000', 'a3000000-0000-0000-0000-000000000000',
          'a1000000-0000-0000-0000-000000000000', 'a2000000-0000-0000-0000-000000000000',
          '2030-01-07 12:15+00', '2030-01-07 12:45+00')$$, 1, 'horário cancelado fica livre de novo');
select pg_temp.afeta($$update public.clinica_config set cor_primaria = '#000000'$$, 0, 'recepção não muda o visual');
select pg_temp.espera_erro($$insert into public.servicos (clinica_id, nome) values ('a0000000-0000-0000-0000-000000000000', 'x')$$, 'recepção não cria serviço');
select pg_temp.afeta($$update public.membros set papel = 'dono'$$, 0, 'recepção não vira dono');
select pg_temp.afeta($$update public.conversas set ia_pausada = true$$, 1, 'recepção pausa a IA só na A');
reset role;

-- clínica desativada perde o acesso
update public.clinicas set ativa = false where id = 'a0000000-0000-0000-0000-000000000000';
set local role authenticated;
select pg_temp.confere('select count(*) from public.pacientes', 0, 'clínica desativada não acessa nada');
reset role;

rollback;
