/* =====================================================================
   PROJETO 3 - ÁREA DE DADOS (ENGENHARIA DE DADOS)
   Script 03 - Transformação BRONZE -> PRATA + Qualidade de Dados
   ---------------------------------------------------------------------
   Executar conectado no banco: area_dados
   Depois de criar, rode:  CALL controle.sp_executar_pipeline();
   ===================================================================== */

-- ---------------------------------------------------------------------
-- VIEW de staging: aplica as funções de limpeza e a validação linha a linha.
-- Não grava nada: serve para "enxergar" o dado tratado antes da carga.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW prata.vw_staging_entregas AS
WITH limpo AS (
    SELECT r.id_raw,
           r.id_lote,
           r.dt_ingestao,
           upper(trim(r.id_pedido))          AS id_pedido,
           prata.fn_texto(r.cliente)         AS cliente,
           prata.fn_texto(r.cidade)          AS cidade,
           prata.fn_uf(r.uf)                 AS uf,
           prata.fn_data(r.data_pedido)      AS data_pedido,
           prata.fn_data(r.data_prevista)    AS data_prevista,
           prata.fn_data(r.data_entrega)     AS data_entrega,
           prata.fn_texto(r.transportadora)  AS transportadora,
           prata.fn_numero(r.valor_frete)    AS valor_frete,
           upper(trim(r.status))             AS status,
           NULLIF(trim(r.avaliacao), '')     AS avaliacao_txt,
           to_jsonb(r)                       AS registro
      FROM bronze.entregas_raw r
)
SELECT l.*,
       CASE WHEN l.avaliacao_txt ~ '^-?\d+$' THEN l.avaliacao_txt::int END AS avaliacao,
       CASE
         WHEN l.id_pedido IS NULL OR l.id_pedido = ''          THEN 'Pedido sem identificador'
         WHEN l.cliente IS NULL                                 THEN 'Cliente não informado'
         WHEN l.uf IS NULL
           OR NOT EXISTS (SELECT 1 FROM prata.dim_regiao d WHERE d.uf = l.uf)
                                                                THEN 'UF inválida'
         WHEN l.data_pedido IS NULL                             THEN 'Data do pedido inválida'
         WHEN l.data_prevista IS NULL                           THEN 'Data prevista inválida'
         WHEN l.status NOT IN ('ENTREGUE','EM TRANSITO','DEVOLVIDO')
                                                                THEN 'Status desconhecido'
         WHEN l.status = 'ENTREGUE' AND l.data_entrega IS NULL  THEN 'Entregue sem data de entrega'
         WHEN l.data_entrega < l.data_pedido                    THEN 'Entrega anterior ao pedido'
         WHEN l.valor_frete IS NULL OR l.valor_frete < 0        THEN 'Frete inválido'
         WHEN l.avaliacao_txt IS NOT NULL
          AND (l.avaliacao_txt !~ '^-?\d+$' OR l.avaliacao_txt::int NOT BETWEEN 1 AND 5)
                                                                THEN 'Avaliação fora da faixa 1-5'
       END AS motivo_rejeicao
  FROM limpo l;

-- ---------------------------------------------------------------------
-- PROCEDURE principal: processa todos os lotes ABERTOS da bronze
--   1. separa válidos x rejeitados (com o motivo)
--   2. remove duplicidades (ROW_NUMBER) - fica a versão mais "avançada"
--      do pedido (ENTREGUE/DEVOLVIDO vence EM TRANSITO) e a mais recente
--   3. faz UPSERT na prata (reprocessar não duplica nada)
--   4. fecha os lotes e grava o log
--   Tudo numa única transação: ou carrega tudo, ou nada.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE controle.sp_bronze_para_prata()
LANGUAGE plpgsql
AS $$
DECLARE
    v_inicio  TIMESTAMP := clock_timestamp();
    v_lidas   INT;
    v_ok      INT;
    v_erro    INT;
    v_dup     INT;
    v_lote    INT;
BEGIN
    SELECT max(id_lote) INTO v_lote FROM controle.lote WHERE status = 'ABERTO';
    IF v_lote IS NULL THEN
        RAISE NOTICE 'Nenhum lote aberto para processar.';
        RETURN;
    END IF;

    CREATE TEMP TABLE tmp_staging ON COMMIT DROP AS
    SELECT s.*
      FROM prata.vw_staging_entregas s
      JOIN controle.lote l ON l.id_lote = s.id_lote
     WHERE l.status = 'ABERTO';
    GET DIAGNOSTICS v_lidas = ROW_COUNT;

    -- 1) Rejeitados por regra de qualidade
    INSERT INTO prata.entregas_rejeitadas (id_raw, id_pedido, motivo, registro, id_lote)
    SELECT id_raw, id_pedido, motivo_rejeicao, registro, id_lote
      FROM tmp_staging
     WHERE motivo_rejeicao IS NOT NULL;
    GET DIAGNOSTICS v_erro = ROW_COUNT;

    -- 2) Duplicados (entre os válidos)
    CREATE TEMP TABLE tmp_validos ON COMMIT DROP AS
    SELECT *,
           ROW_NUMBER() OVER (PARTITION BY id_pedido
                              ORDER BY CASE status WHEN 'EM TRANSITO' THEN 1 ELSE 0 END,
                                       dt_ingestao DESC, id_raw DESC) AS ordem
      FROM tmp_staging
     WHERE motivo_rejeicao IS NULL;

    INSERT INTO prata.entregas_rejeitadas (id_raw, id_pedido, motivo, registro, id_lote)
    SELECT id_raw, id_pedido, 'Registro duplicado (versão descartada)', registro, id_lote
      FROM tmp_validos WHERE ordem > 1;
    GET DIAGNOSTICS v_dup = ROW_COUNT;

    -- 3) Upsert na prata
    INSERT INTO prata.entregas (id_pedido, cliente, cidade, uf, data_pedido, data_prevista,
                                data_entrega, transportadora, valor_frete, status,
                                avaliacao, id_lote)
    SELECT id_pedido, cliente, cidade, uf, data_pedido, data_prevista, data_entrega,
           transportadora, valor_frete, status, avaliacao, id_lote
      FROM tmp_validos
     WHERE ordem = 1
    ON CONFLICT (id_pedido) DO UPDATE
       SET cliente = EXCLUDED.cliente, cidade = EXCLUDED.cidade, uf = EXCLUDED.uf,
           data_pedido = EXCLUDED.data_pedido, data_prevista = EXCLUDED.data_prevista,
           data_entrega = EXCLUDED.data_entrega, transportadora = EXCLUDED.transportadora,
           valor_frete = EXCLUDED.valor_frete, status = EXCLUDED.status,
           avaliacao = EXCLUDED.avaliacao, id_lote = EXCLUDED.id_lote,
           dt_processamento = now();
    GET DIAGNOSTICS v_ok = ROW_COUNT;

    -- 4) Fecha lotes e registra log
    UPDATE controle.lote SET status = 'PROCESSADO' WHERE status = 'ABERTO';

    INSERT INTO controle.log_execucao (id_lote, etapa, linhas_lidas, linhas_ok, linhas_erro, inicio)
    VALUES (v_lote, 'bronze -> prata', v_lidas, v_ok, v_erro + v_dup, v_inicio);

    RAISE NOTICE 'Lidas: % | Carregadas: % | Rejeitadas: % | Duplicadas: %',
                 v_lidas, v_ok, v_erro, v_dup;
END;
$$;

-- ---------------------------------------------------------------------
-- QUALIDADE DE DADOS: bateria de checagens automáticas
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION controle.fn_checagens_qualidade()
RETURNS TABLE (checagem TEXT, resultado TEXT, situacao TEXT) AS $$
BEGIN
    -- 1. Taxa de rejeição aceitável (< 10%)
    RETURN QUERY
    SELECT 'Taxa de rejeição (limite 10%)',
           round(100.0 * r.qtd / NULLIF(b.qtd, 0), 2) || '%',
           CASE WHEN 100.0 * r.qtd / NULLIF(b.qtd, 0) < 10 THEN 'OK' ELSE 'ALERTA' END
      FROM (SELECT count(*) qtd FROM bronze.entregas_raw) b,
           (SELECT count(*) qtd FROM prata.entregas_rejeitadas
             WHERE motivo NOT LIKE 'Registro duplicado%') r;

    -- 2. Reconciliação: todo registro da bronze terminou na prata ou nos rejeitados
    RETURN QUERY
    SELECT 'Reconciliação bronze = prata + rejeitados',
           b.qtd || ' = ' || p.qtd || ' + ' || r.qtd,
           CASE WHEN b.qtd = p.qtd + r.qtd THEN 'OK' ELSE 'ALERTA' END
      FROM (SELECT count(*) qtd FROM bronze.entregas_raw) b,
           (SELECT count(*) qtd FROM prata.entregas) p,
           (SELECT count(*) qtd FROM prata.entregas_rejeitadas) r;

    -- 3. Chave primária sem duplicidade na prata (garantido pela PK, mas conferimos)
    RETURN QUERY
    SELECT 'Pedidos duplicados na prata',
           count(*)::text,
           CASE WHEN count(*) = 0 THEN 'OK' ELSE 'ERRO' END
      FROM (SELECT id_pedido FROM prata.entregas GROUP BY 1 HAVING count(*) > 1) d;

    -- 4. Fretes fora do padrão (outliers: acima de média + 3 desvios)
    RETURN QUERY
    SELECT 'Fretes outliers (> média + 3 desvios)',
           count(*)::text,
           CASE WHEN count(*) = 0 THEN 'OK' ELSE 'ALERTA' END
      FROM prata.entregas e,
           (SELECT avg(valor_frete) m, stddev(valor_frete) dp FROM prata.entregas) s
     WHERE e.valor_frete > s.m + 3 * s.dp;

    -- 5. Datas no futuro
    RETURN QUERY
    SELECT 'Pedidos com data futura',
           count(*)::text,
           CASE WHEN count(*) = 0 THEN 'OK' ELSE 'ERRO' END
      FROM prata.entregas WHERE data_pedido > current_date;

    -- 6. Completude da avaliação entre os entregues
    RETURN QUERY
    SELECT 'Entregues com avaliação preenchida',
           round(100.0 * count(avaliacao) / NULLIF(count(*), 0), 1) || '%',
           CASE WHEN 100.0 * count(avaliacao) / NULLIF(count(*), 0) >= 70 THEN 'OK' ELSE 'ALERTA' END
      FROM prata.entregas WHERE status = 'ENTREGUE';
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------
-- ORQUESTRADOR: roda o pipeline inteiro com um único CALL
-- (a materialized view da camada ouro é criada no script 04)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE controle.sp_executar_pipeline()
LANGUAGE plpgsql
AS $$
DECLARE
    v_inicio TIMESTAMP := clock_timestamp();
BEGIN
    CALL controle.sp_bronze_para_prata();

    IF to_regclass('ouro.mv_painel_executivo') IS NOT NULL THEN
        REFRESH MATERIALIZED VIEW ouro.mv_painel_executivo;
        REFRESH MATERIALIZED VIEW ouro.mv_ranking_transportadoras;
        INSERT INTO controle.log_execucao (etapa, inicio)
        VALUES ('refresh camada ouro', v_inicio);
    END IF;
END;
$$;
