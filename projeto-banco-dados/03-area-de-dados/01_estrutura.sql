/* =====================================================================
   PROJETO 3 - ÁREA DE DADOS (ENGENHARIA DE DADOS)
   "Pipeline de Entregas em Arquitetura Medalhão (Bronze, Prata, Ouro)"
   Script 01 - Estrutura (schemas, tabelas, funções de limpeza, triggers)
   ---------------------------------------------------------------------
   Executar conectado no banco: area_dados

   BRONZE  -> dado cru, exatamente como chegou (tudo TEXT) + metadados
   PRATA   -> dado limpo, tipado, sem duplicidade, com regras validadas
   OURO    -> VIEWS de negócio (KPIs) prontas para BI / análise
   CONTROLE-> log de execuções, rejeitados e checagens de qualidade
   ===================================================================== */

DROP SCHEMA IF EXISTS ouro, prata, bronze, controle CASCADE;
CREATE SCHEMA bronze;
CREATE SCHEMA prata;
CREATE SCHEMA ouro;
CREATE SCHEMA controle;

-- ---------------------------------------------------------------------
-- CONTROLE: lotes de carga e log de execução do pipeline
-- ---------------------------------------------------------------------
CREATE TABLE controle.lote (
    id_lote      SERIAL PRIMARY KEY,
    descricao    VARCHAR(100),
    dt_abertura  TIMESTAMP NOT NULL DEFAULT now(),
    status       VARCHAR(15) NOT NULL DEFAULT 'ABERTO'   -- ABERTO / PROCESSADO
);

CREATE TABLE controle.log_execucao (
    id_log        SERIAL PRIMARY KEY,
    id_lote       INT REFERENCES controle.lote(id_lote),
    etapa         VARCHAR(40) NOT NULL,
    linhas_lidas  INT,
    linhas_ok     INT,
    linhas_erro   INT,
    inicio        TIMESTAMP NOT NULL,
    fim           TIMESTAMP NOT NULL DEFAULT clock_timestamp(),
    duracao       INTERVAL GENERATED ALWAYS AS (fim - inicio) STORED
);

-- ---------------------------------------------------------------------
-- BRONZE: cópia fiel do arquivo de origem
-- ---------------------------------------------------------------------
CREATE TABLE bronze.entregas_raw (
    id_raw          BIGSERIAL PRIMARY KEY,
    id_pedido       TEXT,
    cliente         TEXT,
    cidade          TEXT,
    uf              TEXT,
    data_pedido     TEXT,
    data_prevista   TEXT,
    data_entrega    TEXT,
    transportadora  TEXT,
    valor_frete     TEXT,
    status          TEXT,
    avaliacao       TEXT,
    -- metadados de ingestão
    arquivo_origem  TEXT,
    id_lote         INT REFERENCES controle.lote(id_lote),
    dt_ingestao     TIMESTAMP NOT NULL DEFAULT clock_timestamp()
);

-- TRIGGER: toda linha que entra na bronze é carimbada com o lote aberto.
-- Se não houver lote aberto, um novo é criado automaticamente.
CREATE OR REPLACE FUNCTION controle.fn_carimba_lote()
RETURNS TRIGGER AS $$
DECLARE
    v_lote INT;
BEGIN
    IF NEW.id_lote IS NULL THEN
        SELECT max(id_lote) INTO v_lote FROM controle.lote WHERE status = 'ABERTO';
        IF v_lote IS NULL THEN
            INSERT INTO controle.lote (descricao)
            VALUES ('Lote automático - ' || COALESCE(NEW.arquivo_origem, 'sem arquivo'))
            RETURNING id_lote INTO v_lote;
        END IF;
        NEW.id_lote := v_lote;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bronze_lote
BEFORE INSERT ON bronze.entregas_raw
FOR EACH ROW EXECUTE FUNCTION controle.fn_carimba_lote();

-- ---------------------------------------------------------------------
-- FUNÇÕES DE LIMPEZA (reutilizáveis) - retornam NULL quando não dá pra converter
-- ---------------------------------------------------------------------

-- Aceita AAAA-MM-DD, DD/MM/AAAA e DD-MM-AAAA. Datas impossíveis (31/02) viram NULL.
CREATE OR REPLACE FUNCTION prata.fn_data(p TEXT)
RETURNS DATE AS $$
DECLARE
    t TEXT := trim(p);
BEGIN
    IF t IS NULL OR t = '' THEN
        RETURN NULL;
    ELSIF t ~ '^\d{4}-\d{2}-\d{2}$' THEN
        RETURN to_date(t, 'YYYY-MM-DD');
    ELSIF t ~ '^\d{2}/\d{2}/\d{4}$' THEN
        RETURN make_date(substr(t,7,4)::int, substr(t,4,2)::int, substr(t,1,2)::int);
    ELSIF t ~ '^\d{2}-\d{2}-\d{4}$' THEN
        RETURN make_date(substr(t,7,4)::int, substr(t,4,2)::int, substr(t,1,2)::int);
    END IF;
    RETURN NULL;
EXCEPTION WHEN others THEN
    RETURN NULL;           -- ex.: 31/02/2025
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- "R$ 12,50" / "12,50" / "12.50" -> 12.50
CREATE OR REPLACE FUNCTION prata.fn_numero(p TEXT)
RETURNS NUMERIC AS $$
BEGIN
    RETURN replace(regexp_replace(trim(p), '[^0-9,.\-]', '', 'g'), ',', '.')::numeric;
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- "go" / "Goiás" / " GO " -> 'GO'
CREATE OR REPLACE FUNCTION prata.fn_uf(p TEXT)
RETURNS CHAR(2) AS $$
    SELECT CASE
             WHEN length(trim(p)) = 2 THEN upper(trim(p))
             ELSE CASE lower(trim(p))
                    WHEN 'goiás' THEN 'GO' WHEN 'são paulo' THEN 'SP'
                    WHEN 'rio de janeiro' THEN 'RJ' WHEN 'minas gerais' THEN 'MG'
                    ELSE NULL END
           END;
$$ LANGUAGE sql IMMUTABLE;

-- "  JOÃO LUCAS " -> "João Lucas"
CREATE OR REPLACE FUNCTION prata.fn_texto(p TEXT)
RETURNS TEXT AS $$
    SELECT NULLIF(initcap(regexp_replace(trim(p), '\s+', ' ', 'g')), '');
$$ LANGUAGE sql IMMUTABLE;

-- ---------------------------------------------------------------------
-- PRATA: dado confiável
-- ---------------------------------------------------------------------
CREATE TABLE prata.dim_regiao (       -- tabela de apoio (de-para UF -> região)
    uf      CHAR(2) PRIMARY KEY,
    estado  VARCHAR(30) NOT NULL,
    regiao  VARCHAR(15) NOT NULL
);
INSERT INTO prata.dim_regiao VALUES
 ('AC','Acre','Norte'),('AP','Amapá','Norte'),('AM','Amazonas','Norte'),('PA','Pará','Norte'),
 ('RO','Rondônia','Norte'),('RR','Roraima','Norte'),('TO','Tocantins','Norte'),
 ('AL','Alagoas','Nordeste'),('BA','Bahia','Nordeste'),('CE','Ceará','Nordeste'),
 ('MA','Maranhão','Nordeste'),('PB','Paraíba','Nordeste'),('PE','Pernambuco','Nordeste'),
 ('PI','Piauí','Nordeste'),('RN','Rio Grande do Norte','Nordeste'),('SE','Sergipe','Nordeste'),
 ('DF','Distrito Federal','Centro-Oeste'),('GO','Goiás','Centro-Oeste'),
 ('MT','Mato Grosso','Centro-Oeste'),('MS','Mato Grosso do Sul','Centro-Oeste'),
 ('ES','Espírito Santo','Sudeste'),('MG','Minas Gerais','Sudeste'),
 ('RJ','Rio de Janeiro','Sudeste'),('SP','São Paulo','Sudeste'),
 ('PR','Paraná','Sul'),('RS','Rio Grande do Sul','Sul'),('SC','Santa Catarina','Sul');

CREATE TABLE prata.entregas (
    id_pedido       VARCHAR(10)   PRIMARY KEY,
    cliente         VARCHAR(100)  NOT NULL,
    cidade          VARCHAR(80)   NOT NULL,
    uf              CHAR(2)       NOT NULL REFERENCES prata.dim_regiao(uf),
    data_pedido     DATE          NOT NULL,
    data_prevista   DATE          NOT NULL,
    data_entrega    DATE,
    transportadora  VARCHAR(40)   NOT NULL,
    valor_frete     NUMERIC(10,2) NOT NULL CHECK (valor_frete >= 0),
    status          VARCHAR(15)   NOT NULL CHECK (status IN ('ENTREGUE','EM TRANSITO','DEVOLVIDO')),
    avaliacao       SMALLINT      CHECK (avaliacao BETWEEN 1 AND 5),
    -- colunas calculadas pelo próprio banco
    dias_entrega    INT     GENERATED ALWAYS AS (data_entrega - data_pedido) STORED,
    atrasada        BOOLEAN GENERATED ALWAYS AS (data_entrega > data_prevista) STORED,
    id_lote         INT,
    dt_processamento TIMESTAMP NOT NULL DEFAULT now(),
    CHECK (data_entrega IS NULL OR data_entrega >= data_pedido)
);

CREATE TABLE prata.entregas_rejeitadas (
    id_rejeicao  SERIAL PRIMARY KEY,
    id_raw       BIGINT,
    id_pedido    TEXT,
    motivo       TEXT NOT NULL,
    registro     JSONB NOT NULL,          -- linha original inteira, para auditoria
    id_lote      INT,
    dt_rejeicao  TIMESTAMP NOT NULL DEFAULT now()
);

-- ÍNDICES pensados para as consultas da camada ouro
CREATE INDEX idx_entregas_transp   ON prata.entregas (transportadora);
CREATE INDEX idx_entregas_uf       ON prata.entregas (uf);
CREATE INDEX idx_entregas_data     ON prata.entregas (data_pedido);
CREATE INDEX idx_entregas_atrasada ON prata.entregas (transportadora) WHERE atrasada;  -- índice parcial
CREATE INDEX idx_rejeitadas_motivo ON prata.entregas_rejeitadas (motivo);
