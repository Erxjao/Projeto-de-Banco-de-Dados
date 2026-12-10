/* =====================================================================
   PROJETO 3 - ÁREA DE DADOS (ENGENHARIA DE DADOS)
   Script 05 - Governança: perfis de acesso (DCL) e performance (índices)
   ---------------------------------------------------------------------
   Executar conectado no banco: area_dados (como superusuário/postgres)
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 1. PERFIS (ROLES) - princípio do menor privilégio
--    engenheiro_dados: mantém o pipeline (bronze, prata, controle)
--    analista_dados  : só LÊ a camada ouro
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'engenheiro_dados') THEN
        CREATE ROLE engenheiro_dados NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'analista_dados') THEN
        CREATE ROLE analista_dados NOLOGIN;
    END IF;
    -- usuário de exemplo para a apresentação (troque a senha!)
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'usr_analista') THEN
        CREATE ROLE usr_analista LOGIN PASSWORD 'analista123' IN ROLE analista_dados;
    END IF;
END $$;

-- ninguém além dos perfis acessa os schemas
REVOKE ALL ON SCHEMA bronze, prata, ouro, controle FROM PUBLIC;

-- Engenheiro de dados
GRANT USAGE ON SCHEMA bronze, prata, ouro, controle TO engenheiro_dados;
GRANT ALL ON ALL TABLES    IN SCHEMA bronze, prata, ouro, controle TO engenheiro_dados;
GRANT ALL ON ALL SEQUENCES IN SCHEMA bronze, prata, controle      TO engenheiro_dados;
GRANT EXECUTE ON ALL FUNCTIONS  IN SCHEMA prata, controle TO engenheiro_dados;
GRANT EXECUTE ON ALL PROCEDURES IN SCHEMA controle        TO engenheiro_dados;

-- Analista de dados: somente leitura na camada ouro
GRANT USAGE  ON SCHEMA ouro TO analista_dados;
GRANT SELECT ON ALL TABLES IN SCHEMA ouro TO analista_dados;   -- inclui views e mat. views
-- (views executam com o privilégio do dono, então o analista lê a ouro
--  sem ter acesso direto às tabelas da prata)

-- Teste de permissão (rode linha a linha no DBeaver):
SET ROLE usr_analista;
SELECT * FROM ouro.vw_kpi_transportadora;        -- funciona
-- SELECT * FROM prata.entregas;                 -- ERRO: permission denied for schema prata
-- SELECT * FROM bronze.entregas_raw;            -- ERRO: permission denied for schema bronze
RESET ROLE;

-- ---------------------------------------------------------------------
-- 2. PERFORMANCE - comparando o plano de execução com e sem índice
-- ---------------------------------------------------------------------

-- Com o índice parcial idx_entregas_atrasada (criado no script 01).
-- Obs.: com poucas linhas o PostgreSQL pode preferir Seq Scan (é mais barato);
-- para forçar a comparação na apresentação: SET enable_seqscan = off;
EXPLAIN ANALYZE
SELECT transportadora, count(*)
  FROM prata.entregas
 WHERE atrasada
 GROUP BY transportadora;

-- Índice de expressão para buscas por nome sem diferenciar maiúsculas
CREATE INDEX IF NOT EXISTS idx_entregas_cliente_lower ON prata.entregas (lower(cliente));

EXPLAIN ANALYZE
SELECT * FROM prata.entregas WHERE lower(cliente) = 'joão lucas';

-- Tamanho de cada tabela/índice do pipeline
SELECT n.nspname AS schema, c.relname AS objeto,
       CASE c.relkind WHEN 'r' THEN 'tabela' WHEN 'i' THEN 'índice'
                      WHEN 'm' THEN 'view materializada' END AS tipo,
       pg_size_pretty(pg_relation_size(c.oid)) AS tamanho
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname IN ('bronze','prata','ouro','controle')
   AND c.relkind IN ('r','i','m')
 ORDER BY pg_relation_size(c.oid) DESC;
