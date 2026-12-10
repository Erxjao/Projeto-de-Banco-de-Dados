/* =====================================================================
   PROJETO 1 - MODELAGEM DIMENSIONAL
   Script 03 - Banco de HOMOLOGAÇÃO (DW) - loja_homologacao
   >>> ESTE É O SCRIPT DE CRIAÇÃO DAS DIMENSÕES E FATOS <<<
   ---------------------------------------------------------------------
   Executar conectado no banco: loja_homologacao

   Como o banco de homologação é "alimentado" pelo de produção:
     1) postgres_fdw  -> as tabelas de produção aparecem aqui como
                         FOREIGN TABLES no schema "origem" (somente leitura)
     2) VIEWS         -> dw.vw_dim_* e dw.vw_fato_vendas fazem a
                         transformação (ETL) em tempo real
     3) PROCEDURE     -> dw.sp_carga_dw() grava as views nas tabelas físicas
                         dim_* / fato_vendas (upsert, SCD tipo 1)
     4) TRIGGERS      -> registram data de atualização das dimensões e
                         auditam cada carga da tabela fato

   Modelo estrela (Star Schema):
                      dim_tempo
                          |
     dim_cliente --- fato_vendas --- dim_produto
                     /    |     \
           dim_vendedor dim_loja dim_pagamento
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 0. CONEXÃO COM A PRODUÇÃO (postgres_fdw)
--    Ajuste usuário/senha conforme o seu PostgreSQL local.
-- ---------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS postgres_fdw;

DROP SERVER IF EXISTS srv_producao CASCADE;
CREATE SERVER srv_producao
       FOREIGN DATA WRAPPER postgres_fdw
       OPTIONS (host 'localhost', port '5432', dbname 'loja_producao');

CREATE USER MAPPING FOR CURRENT_USER
       SERVER srv_producao
       OPTIONS (user 'postgres', password 'postgres');

DROP SCHEMA IF EXISTS origem CASCADE;
CREATE SCHEMA origem;

IMPORT FOREIGN SCHEMA public
       LIMIT TO (lojas, categorias, produtos, clientes, vendedores,
                 formas_pagamento, vendas, itens_venda)
       FROM SERVER srv_producao INTO origem;

-- ---------------------------------------------------------------------
-- 1. SCHEMA DO DATA WAREHOUSE
-- ---------------------------------------------------------------------
DROP SCHEMA IF EXISTS dw CASCADE;
CREATE SCHEMA dw;

-- =====================================================================
-- 2. VIEWS DE TRANSFORMAÇÃO (camada que "alimenta" o DW)
--    Cada view já entrega a dimensão/fato no formato analítico.
-- =====================================================================

-- 2.1 Dimensão Cliente: calcula faixa etária e região a partir da UF
CREATE OR REPLACE VIEW dw.vw_dim_cliente AS
SELECT c.id_cliente,
       c.nome,
       CASE c.sexo WHEN 'M' THEN 'Masculino' WHEN 'F' THEN 'Feminino'
                   ELSE 'Não informado' END                        AS sexo,
       CASE
         WHEN c.data_nascimento IS NULL                         THEN 'Não informado'
         WHEN date_part('year', age(c.data_nascimento)) < 25    THEN '18-24'
         WHEN date_part('year', age(c.data_nascimento)) < 35    THEN '25-34'
         WHEN date_part('year', age(c.data_nascimento)) < 45    THEN '35-44'
         WHEN date_part('year', age(c.data_nascimento)) < 60    THEN '45-59'
         ELSE '60+'
       END                                                         AS faixa_etaria,
       c.cidade,
       c.estado,
       CASE
         WHEN c.estado IN ('AC','AP','AM','PA','RO','RR','TO')               THEN 'Norte'
         WHEN c.estado IN ('AL','BA','CE','MA','PB','PE','PI','RN','SE')     THEN 'Nordeste'
         WHEN c.estado IN ('DF','GO','MT','MS')                              THEN 'Centro-Oeste'
         WHEN c.estado IN ('ES','MG','RJ','SP')                              THEN 'Sudeste'
         WHEN c.estado IN ('PR','RS','SC')                                   THEN 'Sul'
         ELSE 'Não informado'
       END                                                         AS regiao,
       c.data_cadastro
  FROM origem.clientes c;

-- 2.2 Dimensão Produto: desnormaliza a categoria dentro do produto
CREATE OR REPLACE VIEW dw.vw_dim_produto AS
SELECT p.id_produto,
       p.nome,
       COALESCE(p.marca, 'Sem marca') AS marca,
       ca.nome                        AS categoria,
       p.preco_venda                  AS preco_atual,
       CASE WHEN p.preco_venda >= 2000 THEN 'Premium'
            WHEN p.preco_venda >= 300  THEN 'Intermediário'
            ELSE 'Básico' END          AS faixa_preco,
       p.ativo
  FROM origem.produtos p
  JOIN origem.categorias ca ON ca.id_categoria = p.id_categoria;

-- 2.3 Dimensão Vendedor: traz a loja do vendedor
CREATE OR REPLACE VIEW dw.vw_dim_vendedor AS
SELECT ve.id_vendedor,
       ve.nome,
       l.nome                                         AS loja,
       ve.data_admissao,
       date_part('year', age(ve.data_admissao))::int  AS anos_empresa
  FROM origem.vendedores ve
  JOIN origem.lojas l ON l.id_loja = ve.id_loja;

-- 2.4 Dimensão Loja
CREATE OR REPLACE VIEW dw.vw_dim_loja AS
SELECT l.id_loja, l.nome, l.cidade, l.estado,
       CASE WHEN l.nome ILIKE '%online%' THEN 'Online' ELSE 'Física' END AS tipo_loja
  FROM origem.lojas l;

-- 2.5 Dimensão Forma de Pagamento
CREATE OR REPLACE VIEW dw.vw_dim_pagamento AS
SELECT fp.id_forma_pagamento,
       fp.descricao,
       CASE WHEN fp.descricao IN ('Cartão de Crédito','Boleto') THEN 'A prazo'
            ELSE 'À vista' END AS tipo_pagamento
  FROM origem.formas_pagamento fp;

-- 2.6 Fato Vendas (grão = 1 linha por ITEM vendido; vendas canceladas ficam de fora)
CREATE OR REPLACE VIEW dw.vw_fato_vendas AS
SELECT iv.id_item,
       v.id_venda,
       to_char(v.data_venda, 'YYYYMMDD')::int                AS sk_tempo,
       v.id_cliente,
       iv.id_produto,
       v.id_vendedor,
       v.id_loja,
       v.id_forma_pagamento,
       iv.quantidade,
       iv.preco_unitario,
       iv.desconto,
       (iv.quantidade * iv.preco_unitario)                   AS valor_bruto,
       (iv.quantidade * iv.preco_unitario - iv.desconto)     AS valor_liquido,
       (iv.quantidade * p.preco_custo)                       AS custo_total,
       (iv.quantidade * iv.preco_unitario - iv.desconto
        - iv.quantidade * p.preco_custo)                     AS lucro
  FROM origem.itens_venda iv
  JOIN origem.vendas   v ON v.id_venda   = iv.id_venda
  JOIN origem.produtos p ON p.id_produto = iv.id_produto
 WHERE v.status <> 'CANCELADA';

-- =====================================================================
-- 3. TABELAS FÍSICAS DO MODELO ESTRELA (DIMENSÕES E FATO)
-- =====================================================================

-- 3.1 Dimensão Tempo (gerada, não vem da produção)
CREATE TABLE dw.dim_tempo (
    sk_tempo       INT PRIMARY KEY,           -- formato AAAAMMDD
    data           DATE        NOT NULL UNIQUE,
    ano            SMALLINT    NOT NULL,
    semestre       SMALLINT    NOT NULL,
    trimestre      SMALLINT    NOT NULL,
    mes            SMALLINT    NOT NULL,
    nome_mes       VARCHAR(12) NOT NULL,
    ano_mes        CHAR(7)     NOT NULL,      -- ex.: 2025-03
    dia            SMALLINT    NOT NULL,
    dia_semana     SMALLINT    NOT NULL,      -- 0 = domingo
    nome_dia       VARCHAR(15) NOT NULL,
    fim_de_semana  BOOLEAN     NOT NULL
);

INSERT INTO dw.dim_tempo
SELECT to_char(d, 'YYYYMMDD')::int,
       d::date,
       EXTRACT(YEAR    FROM d),
       CASE WHEN EXTRACT(MONTH FROM d) <= 6 THEN 1 ELSE 2 END,
       EXTRACT(QUARTER FROM d),
       EXTRACT(MONTH   FROM d),
       (ARRAY['Janeiro','Fevereiro','Março','Abril','Maio','Junho','Julho',
              'Agosto','Setembro','Outubro','Novembro','Dezembro'])[EXTRACT(MONTH FROM d)],
       to_char(d, 'YYYY-MM'),
       EXTRACT(DAY FROM d),
       EXTRACT(DOW FROM d),
       (ARRAY['Domingo','Segunda-feira','Terça-feira','Quarta-feira',
              'Quinta-feira','Sexta-feira','Sábado'])[EXTRACT(DOW FROM d) + 1],
       EXTRACT(DOW FROM d) IN (0, 6)
  FROM generate_series(DATE '2023-01-01', DATE '2027-12-31', INTERVAL '1 day') d;

-- 3.2 Dimensões com chave substituta (surrogate key = sk_*)
--     e chave natural (id_* da produção) para fazer o "de-para"
CREATE TABLE dw.dim_cliente (
    sk_cliente      SERIAL PRIMARY KEY,
    id_cliente      INT          NOT NULL UNIQUE,
    nome            VARCHAR(120) NOT NULL,
    sexo            VARCHAR(15),
    faixa_etaria    VARCHAR(15),
    cidade          VARCHAR(80),
    estado          CHAR(2),
    regiao          VARCHAR(15),
    data_cadastro   DATE,
    dt_carga        TIMESTAMP NOT NULL DEFAULT now(),
    dt_atualizacao  TIMESTAMP
);

CREATE TABLE dw.dim_produto (
    sk_produto      SERIAL PRIMARY KEY,
    id_produto      INT          NOT NULL UNIQUE,
    nome            VARCHAR(120) NOT NULL,
    marca           VARCHAR(60),
    categoria       VARCHAR(60),
    preco_atual     NUMERIC(10,2),
    faixa_preco     VARCHAR(15),
    ativo           BOOLEAN,
    dt_carga        TIMESTAMP NOT NULL DEFAULT now(),
    dt_atualizacao  TIMESTAMP
);

CREATE TABLE dw.dim_vendedor (
    sk_vendedor     SERIAL PRIMARY KEY,
    id_vendedor     INT          NOT NULL UNIQUE,
    nome            VARCHAR(120) NOT NULL,
    loja            VARCHAR(80),
    data_admissao   DATE,
    anos_empresa    INT,
    dt_carga        TIMESTAMP NOT NULL DEFAULT now(),
    dt_atualizacao  TIMESTAMP
);

CREATE TABLE dw.dim_loja (
    sk_loja         SERIAL PRIMARY KEY,
    id_loja         INT         NOT NULL UNIQUE,
    nome            VARCHAR(80) NOT NULL,
    cidade          VARCHAR(80),
    estado          CHAR(2),
    tipo_loja       VARCHAR(10),
    dt_carga        TIMESTAMP NOT NULL DEFAULT now(),
    dt_atualizacao  TIMESTAMP
);

CREATE TABLE dw.dim_pagamento (
    sk_pagamento        SERIAL PRIMARY KEY,
    id_forma_pagamento  INT         NOT NULL UNIQUE,
    descricao           VARCHAR(40) NOT NULL,
    tipo_pagamento      VARCHAR(10),
    dt_carga            TIMESTAMP NOT NULL DEFAULT now(),
    dt_atualizacao      TIMESTAMP
);

-- 3.3 Tabela Fato
CREATE TABLE dw.fato_vendas (
    id_item         INT PRIMARY KEY,          -- grão: item da venda
    id_venda        INT NOT NULL,             -- dimensão degenerada (nº da venda)
    sk_tempo        INT NOT NULL REFERENCES dw.dim_tempo(sk_tempo),
    sk_cliente      INT NOT NULL REFERENCES dw.dim_cliente(sk_cliente),
    sk_produto      INT NOT NULL REFERENCES dw.dim_produto(sk_produto),
    sk_vendedor     INT NOT NULL REFERENCES dw.dim_vendedor(sk_vendedor),
    sk_loja         INT NOT NULL REFERENCES dw.dim_loja(sk_loja),
    sk_pagamento    INT NOT NULL REFERENCES dw.dim_pagamento(sk_pagamento),
    -- métricas
    quantidade      INT           NOT NULL,
    preco_unitario  NUMERIC(10,2) NOT NULL,
    desconto        NUMERIC(10,2) NOT NULL,
    valor_bruto     NUMERIC(12,2) NOT NULL,
    valor_liquido   NUMERIC(12,2) NOT NULL,
    custo_total     NUMERIC(12,2) NOT NULL,
    lucro           NUMERIC(12,2) NOT NULL,
    dt_carga        TIMESTAMP     NOT NULL DEFAULT now()
);

CREATE INDEX idx_fato_tempo    ON dw.fato_vendas(sk_tempo);
CREATE INDEX idx_fato_cliente  ON dw.fato_vendas(sk_cliente);
CREATE INDEX idx_fato_produto  ON dw.fato_vendas(sk_produto);
CREATE INDEX idx_fato_vendedor ON dw.fato_vendas(sk_vendedor);

-- 3.4 Log das cargas
CREATE TABLE dw.log_carga (
    id_log       SERIAL PRIMARY KEY,
    tabela       VARCHAR(40) NOT NULL,
    operacao     VARCHAR(10) NOT NULL,
    qtd_linhas   INT         NOT NULL,
    dt_execucao  TIMESTAMP   NOT NULL DEFAULT now()
);

-- =====================================================================
-- 4. TRIGGERS DO DW
-- =====================================================================

-- 4.1 Toda vez que uma linha de dimensão muda, grava a data de atualização
CREATE OR REPLACE FUNCTION dw.fn_marca_atualizacao()
RETURNS TRIGGER AS $$
BEGIN
    NEW.dt_atualizacao := now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_dim_cliente_upd   BEFORE UPDATE ON dw.dim_cliente
    FOR EACH ROW EXECUTE FUNCTION dw.fn_marca_atualizacao();
CREATE TRIGGER trg_dim_produto_upd   BEFORE UPDATE ON dw.dim_produto
    FOR EACH ROW EXECUTE FUNCTION dw.fn_marca_atualizacao();
CREATE TRIGGER trg_dim_vendedor_upd  BEFORE UPDATE ON dw.dim_vendedor
    FOR EACH ROW EXECUTE FUNCTION dw.fn_marca_atualizacao();
CREATE TRIGGER trg_dim_loja_upd      BEFORE UPDATE ON dw.dim_loja
    FOR EACH ROW EXECUTE FUNCTION dw.fn_marca_atualizacao();
CREATE TRIGGER trg_dim_pagamento_upd BEFORE UPDATE ON dw.dim_pagamento
    FOR EACH ROW EXECUTE FUNCTION dw.fn_marca_atualizacao();

-- 4.2 Auditoria da fato: conta quantas linhas cada comando inseriu/alterou/excluiu
--     (trigger de comando com "transition tables")
CREATE OR REPLACE FUNCTION dw.fn_log_fato()
RETURNS TRIGGER AS $$
DECLARE
    v_qtd INT;
BEGIN
    IF TG_OP = 'DELETE' THEN
        SELECT count(*) INTO v_qtd FROM linhas_antigas;
    ELSE
        SELECT count(*) INTO v_qtd FROM linhas_novas;
    END IF;
    IF v_qtd > 0 THEN
        INSERT INTO dw.log_carga (tabela, operacao, qtd_linhas)
        VALUES (TG_TABLE_NAME, TG_OP, v_qtd);
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_fato_log_ins AFTER INSERT ON dw.fato_vendas
    REFERENCING NEW TABLE AS linhas_novas
    FOR EACH STATEMENT EXECUTE FUNCTION dw.fn_log_fato();
CREATE TRIGGER trg_fato_log_upd AFTER UPDATE ON dw.fato_vendas
    REFERENCING NEW TABLE AS linhas_novas
    FOR EACH STATEMENT EXECUTE FUNCTION dw.fn_log_fato();
CREATE TRIGGER trg_fato_log_del AFTER DELETE ON dw.fato_vendas
    REFERENCING OLD TABLE AS linhas_antigas
    FOR EACH STATEMENT EXECUTE FUNCTION dw.fn_log_fato();

-- =====================================================================
-- 5. PROCEDURE DE CARGA (views -> tabelas físicas)
--    Upsert: insere o que é novo e atualiza só o que mudou (SCD tipo 1)
-- =====================================================================
CREATE OR REPLACE PROCEDURE dw.sp_carga_dw()
LANGUAGE plpgsql
AS $$
BEGIN
    -- Dimensão Cliente
    INSERT INTO dw.dim_cliente (id_cliente, nome, sexo, faixa_etaria, cidade, estado, regiao, data_cadastro)
    SELECT id_cliente, nome, sexo, faixa_etaria, cidade, estado, regiao, data_cadastro
      FROM dw.vw_dim_cliente
    ON CONFLICT (id_cliente) DO UPDATE
       SET nome = EXCLUDED.nome, sexo = EXCLUDED.sexo, faixa_etaria = EXCLUDED.faixa_etaria,
           cidade = EXCLUDED.cidade, estado = EXCLUDED.estado, regiao = EXCLUDED.regiao,
           data_cadastro = EXCLUDED.data_cadastro
     WHERE (dw.dim_cliente.nome, dw.dim_cliente.sexo, dw.dim_cliente.faixa_etaria,
            dw.dim_cliente.cidade, dw.dim_cliente.estado, dw.dim_cliente.regiao)
           IS DISTINCT FROM
           (EXCLUDED.nome, EXCLUDED.sexo, EXCLUDED.faixa_etaria,
            EXCLUDED.cidade, EXCLUDED.estado, EXCLUDED.regiao);

    -- Dimensão Produto
    INSERT INTO dw.dim_produto (id_produto, nome, marca, categoria, preco_atual, faixa_preco, ativo)
    SELECT id_produto, nome, marca, categoria, preco_atual, faixa_preco, ativo
      FROM dw.vw_dim_produto
    ON CONFLICT (id_produto) DO UPDATE
       SET nome = EXCLUDED.nome, marca = EXCLUDED.marca, categoria = EXCLUDED.categoria,
           preco_atual = EXCLUDED.preco_atual, faixa_preco = EXCLUDED.faixa_preco,
           ativo = EXCLUDED.ativo
     WHERE (dw.dim_produto.nome, dw.dim_produto.marca, dw.dim_produto.categoria,
            dw.dim_produto.preco_atual, dw.dim_produto.ativo)
           IS DISTINCT FROM
           (EXCLUDED.nome, EXCLUDED.marca, EXCLUDED.categoria,
            EXCLUDED.preco_atual, EXCLUDED.ativo);

    -- Dimensão Vendedor
    INSERT INTO dw.dim_vendedor (id_vendedor, nome, loja, data_admissao, anos_empresa)
    SELECT id_vendedor, nome, loja, data_admissao, anos_empresa
      FROM dw.vw_dim_vendedor
    ON CONFLICT (id_vendedor) DO UPDATE
       SET nome = EXCLUDED.nome, loja = EXCLUDED.loja,
           data_admissao = EXCLUDED.data_admissao, anos_empresa = EXCLUDED.anos_empresa
     WHERE (dw.dim_vendedor.nome, dw.dim_vendedor.loja, dw.dim_vendedor.anos_empresa)
           IS DISTINCT FROM (EXCLUDED.nome, EXCLUDED.loja, EXCLUDED.anos_empresa);

    -- Dimensão Loja
    INSERT INTO dw.dim_loja (id_loja, nome, cidade, estado, tipo_loja)
    SELECT id_loja, nome, cidade, estado, tipo_loja FROM dw.vw_dim_loja
    ON CONFLICT (id_loja) DO UPDATE
       SET nome = EXCLUDED.nome, cidade = EXCLUDED.cidade,
           estado = EXCLUDED.estado, tipo_loja = EXCLUDED.tipo_loja
     WHERE (dw.dim_loja.nome, dw.dim_loja.cidade, dw.dim_loja.estado)
           IS DISTINCT FROM (EXCLUDED.nome, EXCLUDED.cidade, EXCLUDED.estado);

    -- Dimensão Pagamento
    INSERT INTO dw.dim_pagamento (id_forma_pagamento, descricao, tipo_pagamento)
    SELECT id_forma_pagamento, descricao, tipo_pagamento FROM dw.vw_dim_pagamento
    ON CONFLICT (id_forma_pagamento) DO UPDATE
       SET descricao = EXCLUDED.descricao, tipo_pagamento = EXCLUDED.tipo_pagamento
     WHERE dw.dim_pagamento.descricao IS DISTINCT FROM EXCLUDED.descricao;

    -- Fato: remove itens que deixaram de existir/foram cancelados na produção
    DELETE FROM dw.fato_vendas f
     WHERE NOT EXISTS (SELECT 1 FROM dw.vw_fato_vendas v WHERE v.id_item = f.id_item);

    -- Fato: insere/atualiza trocando as chaves naturais pelas surrogate keys
    INSERT INTO dw.fato_vendas (id_item, id_venda, sk_tempo, sk_cliente, sk_produto,
                                sk_vendedor, sk_loja, sk_pagamento, quantidade,
                                preco_unitario, desconto, valor_bruto, valor_liquido,
                                custo_total, lucro)
    SELECT v.id_item, v.id_venda, v.sk_tempo,
           dc.sk_cliente, dp.sk_produto, dv.sk_vendedor, dl.sk_loja, dpg.sk_pagamento,
           v.quantidade, v.preco_unitario, v.desconto, v.valor_bruto, v.valor_liquido,
           v.custo_total, v.lucro
      FROM dw.vw_fato_vendas v
      JOIN dw.dim_cliente   dc  ON dc.id_cliente          = v.id_cliente
      JOIN dw.dim_produto   dp  ON dp.id_produto          = v.id_produto
      JOIN dw.dim_vendedor  dv  ON dv.id_vendedor         = v.id_vendedor
      JOIN dw.dim_loja      dl  ON dl.id_loja             = v.id_loja
      JOIN dw.dim_pagamento dpg ON dpg.id_forma_pagamento = v.id_forma_pagamento
    ON CONFLICT (id_item) DO UPDATE
       SET sk_tempo = EXCLUDED.sk_tempo, sk_cliente = EXCLUDED.sk_cliente,
           sk_produto = EXCLUDED.sk_produto, sk_vendedor = EXCLUDED.sk_vendedor,
           sk_loja = EXCLUDED.sk_loja, sk_pagamento = EXCLUDED.sk_pagamento,
           quantidade = EXCLUDED.quantidade, preco_unitario = EXCLUDED.preco_unitario,
           desconto = EXCLUDED.desconto, valor_bruto = EXCLUDED.valor_bruto,
           valor_liquido = EXCLUDED.valor_liquido, custo_total = EXCLUDED.custo_total,
           lucro = EXCLUDED.lucro, dt_carga = now()
     WHERE (dw.fato_vendas.quantidade, dw.fato_vendas.preco_unitario, dw.fato_vendas.desconto,
            dw.fato_vendas.sk_tempo, dw.fato_vendas.custo_total)
           IS DISTINCT FROM
           (EXCLUDED.quantidade, EXCLUDED.preco_unitario, EXCLUDED.desconto,
            EXCLUDED.sk_tempo, EXCLUDED.custo_total);

    -- Atualiza o resumo materializado (criado no item 6)
    REFRESH MATERIALIZED VIEW dw.mv_resumo_mensal;
END;
$$;

-- =====================================================================
-- 6. VIEWS ANALÍTICAS (consumo do DW)
-- =====================================================================

-- 6.1 Faturamento por mês (materializada = guarda o resultado em disco)
CREATE MATERIALIZED VIEW dw.mv_resumo_mensal AS
SELECT t.ano, t.mes, t.nome_mes, t.ano_mes,
       count(DISTINCT f.id_venda)         AS qtd_vendas,
       sum(f.quantidade)                  AS itens_vendidos,
       sum(f.valor_liquido)               AS faturamento,
       sum(f.lucro)                       AS lucro,
       round(sum(f.lucro) / NULLIF(sum(f.valor_liquido), 0) * 100, 2) AS margem_pct,
       round(sum(f.valor_liquido) / NULLIF(count(DISTINCT f.id_venda), 0), 2) AS ticket_medio
  FROM dw.fato_vendas f
  JOIN dw.dim_tempo t ON t.sk_tempo = f.sk_tempo
 GROUP BY t.ano, t.mes, t.nome_mes, t.ano_mes
WITH NO DATA;

-- 6.2 Ranking de produtos por faturamento dentro de cada categoria
CREATE OR REPLACE VIEW dw.vw_ranking_produtos AS
SELECT p.categoria,
       p.nome                                  AS produto,
       sum(f.quantidade)                       AS unidades,
       sum(f.valor_liquido)                    AS faturamento,
       sum(f.lucro)                            AS lucro,
       RANK() OVER (PARTITION BY p.categoria
                    ORDER BY sum(f.valor_liquido) DESC) AS posicao_categoria
  FROM dw.fato_vendas f
  JOIN dw.dim_produto p ON p.sk_produto = f.sk_produto
 GROUP BY p.categoria, p.nome;

-- 6.3 Desempenho dos vendedores por ano
CREATE OR REPLACE VIEW dw.vw_desempenho_vendedor AS
SELECT t.ano,
       v.nome                               AS vendedor,
       v.loja,
       count(DISTINCT f.id_venda)           AS qtd_vendas,
       sum(f.valor_liquido)                 AS faturamento,
       round(sum(f.valor_liquido) * 0.02, 2) AS comissao_2pct
  FROM dw.fato_vendas f
  JOIN dw.dim_vendedor v ON v.sk_vendedor = f.sk_vendedor
  JOIN dw.dim_tempo    t ON t.sk_tempo    = f.sk_tempo
 GROUP BY t.ano, v.nome, v.loja;

-- 6.4 Vendas por região / faixa etária do cliente
CREATE OR REPLACE VIEW dw.vw_vendas_regiao_faixa AS
SELECT c.regiao, c.faixa_etaria,
       count(DISTINCT c.sk_cliente) AS clientes,
       sum(f.valor_liquido)         AS faturamento
  FROM dw.fato_vendas f
  JOIN dw.dim_cliente c ON c.sk_cliente = f.sk_cliente
 GROUP BY c.regiao, c.faixa_etaria;

-- =====================================================================
-- 7. PRIMEIRA CARGA
-- =====================================================================
CALL dw.sp_carga_dw();

SELECT 'dim_cliente' AS tabela, count(*) FROM dw.dim_cliente  UNION ALL
SELECT 'dim_produto',  count(*) FROM dw.dim_produto           UNION ALL
SELECT 'dim_vendedor', count(*) FROM dw.dim_vendedor          UNION ALL
SELECT 'dim_loja',     count(*) FROM dw.dim_loja              UNION ALL
SELECT 'dim_pagamento',count(*) FROM dw.dim_pagamento         UNION ALL
SELECT 'dim_tempo',    count(*) FROM dw.dim_tempo             UNION ALL
SELECT 'fato_vendas',  count(*) FROM dw.fato_vendas;
