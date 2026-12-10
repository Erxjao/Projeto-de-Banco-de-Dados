/* =====================================================================
   PROJETO 3 - ÁREA DE DADOS (ENGENHARIA DE DADOS)
   Script 04 - Camada OURO: VIEWS de negócio (KPIs de logística)
   ---------------------------------------------------------------------
   Executar conectado no banco: area_dados
   Estas views são o "produto" da área de dados: é o que o time de
   análise / BI consome. Ninguém de negócio lê bronze ou prata.
   ===================================================================== */

-- ---------------------------------------------------------------------
-- 1. KPI por transportadora (SLA, prazo, satisfação, NPS)
--    NPS adaptado à nota 1-5: promotor = 5, neutro = 4, detrator <= 3
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ouro.vw_kpi_transportadora AS
SELECT transportadora,
       count(*)                                                       AS total_pedidos,
       count(*) FILTER (WHERE status = 'ENTREGUE')                    AS entregues,
       count(*) FILTER (WHERE status = 'DEVOLVIDO')                   AS devolvidos,
       count(*) FILTER (WHERE status = 'EM TRANSITO')                 AS em_transito,
       round(100.0 * count(*) FILTER (WHERE status = 'ENTREGUE' AND NOT atrasada)
             / NULLIF(count(*) FILTER (WHERE status = 'ENTREGUE'), 0), 1) AS pct_no_prazo,
       round(avg(dias_entrega) FILTER (WHERE status = 'ENTREGUE'), 1)  AS media_dias_entrega,
       round(avg(valor_frete), 2)                                      AS frete_medio,
       round(avg(avaliacao), 2)                                        AS nota_media,
       round(100.0 * (count(*) FILTER (WHERE avaliacao = 5)
                    - count(*) FILTER (WHERE avaliacao <= 3))
             / NULLIF(count(avaliacao), 0), 1)                         AS nps
  FROM prata.entregas
 GROUP BY transportadora;

-- ---------------------------------------------------------------------
-- 2. Ranking materializado (guardado em disco, atualizado pelo pipeline)
-- ---------------------------------------------------------------------
CREATE MATERIALIZED VIEW ouro.mv_ranking_transportadoras AS
SELECT k.*,
       RANK() OVER (ORDER BY pct_no_prazo DESC) AS rank_prazo,
       RANK() OVER (ORDER BY nota_media  DESC) AS rank_satisfacao,
       RANK() OVER (ORDER BY frete_medio  ASC) AS rank_preco,
       -- índice composto: 50% prazo, 30% satisfação, 20% preço
       round(0.5 * pct_no_prazo
           + 0.3 * (nota_media / 5 * 100)
           + 0.2 * (100 - frete_medio), 1)     AS score_geral
  FROM ouro.vw_kpi_transportadora k;

-- ---------------------------------------------------------------------
-- 3. Desempenho por UF e região (JOIN com a tabela de apoio)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ouro.vw_desempenho_regiao AS
SELECT r.regiao,
       e.uf,
       r.estado,
       count(*)                                                    AS pedidos,
       round(avg(e.dias_entrega), 1)                               AS media_dias,
       round(100.0 * count(*) FILTER (WHERE e.atrasada)
             / NULLIF(count(e.data_entrega), 0), 1)                AS pct_atraso,
       round(avg(e.valor_frete), 2)                                AS frete_medio,
       round(avg(e.avaliacao), 2)                                  AS nota_media
  FROM prata.entregas e
  JOIN prata.dim_regiao r ON r.uf = e.uf
 GROUP BY r.regiao, e.uf, r.estado;

-- ---------------------------------------------------------------------
-- 4. Evolução mensal com crescimento (LAG) e média móvel de 3 meses
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ouro.vw_evolucao_mensal AS
WITH mensal AS (
    SELECT date_trunc('month', data_pedido)::date             AS mes,
           count(*)                                           AS pedidos,
           sum(valor_frete)                                   AS receita_frete,
           round(100.0 * count(*) FILTER (WHERE atrasada)
                 / NULLIF(count(data_entrega), 0), 1)         AS pct_atraso,
           round(avg(avaliacao), 2)                           AS nota_media
      FROM prata.entregas
     GROUP BY 1
)
SELECT to_char(mes, 'YYYY-MM')                                       AS ano_mes,
       pedidos,
       receita_frete,
       pct_atraso,
       nota_media,
       round(100.0 * (pedidos - LAG(pedidos) OVER w)
             / NULLIF(LAG(pedidos) OVER w, 0), 1)                     AS crescimento_pedidos_pct,
       round(avg(pct_atraso) OVER (w ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 1)
                                                                      AS media_movel_atraso_3m
  FROM mensal
WINDOW w AS (ORDER BY mes);

-- ---------------------------------------------------------------------
-- 5. Clientes em risco (insatisfeitos) - CTE + HAVING + subconsulta
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ouro.vw_clientes_em_risco AS
WITH por_cliente AS (
    SELECT cliente,
           count(*)                               AS pedidos,
           count(*) FILTER (WHERE atrasada)       AS pedidos_atrasados,
           round(avg(avaliacao), 2)               AS nota_media,
           max(data_pedido)                       AS ultimo_pedido
      FROM prata.entregas
     GROUP BY cliente
    HAVING count(avaliacao) >= 3
)
SELECT *,
       CASE WHEN nota_media < 3   THEN 'ALTO'
            WHEN nota_media < 3.8 THEN 'MÉDIO'
            ELSE 'BAIXO' END AS risco_churn
  FROM por_cliente
 WHERE nota_media < (SELECT avg(avaliacao) FROM prata.entregas)   -- abaixo da média geral
 ORDER BY nota_media;

-- ---------------------------------------------------------------------
-- 6. Qualidade de dados (transparência do pipeline)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW ouro.vw_qualidade_dados AS
SELECT motivo,
       count(*)                                                AS registros,
       round(100.0 * count(*) / sum(count(*)) OVER (), 1)       AS pct_do_total_rejeitado
  FROM prata.entregas_rejeitadas
 GROUP BY motivo;

-- ---------------------------------------------------------------------
-- 7. Painel executivo (1 linha) - materializado
-- ---------------------------------------------------------------------
CREATE MATERIALIZED VIEW ouro.mv_painel_executivo AS
SELECT count(*)                                                           AS total_pedidos,
       count(*) FILTER (WHERE status = 'ENTREGUE')                        AS entregues,
       round(100.0 * count(*) FILTER (WHERE status = 'ENTREGUE' AND NOT atrasada)
             / NULLIF(count(*) FILTER (WHERE status = 'ENTREGUE'), 0), 1) AS pct_no_prazo,
       round(avg(dias_entrega), 1)                                        AS media_dias_entrega,
       sum(valor_frete)                                                   AS receita_frete,
       round(avg(avaliacao), 2)                                           AS nota_media,
       (SELECT count(*) FROM prata.entregas_rejeitadas)                   AS registros_rejeitados,
       now()                                                              AS atualizado_em
  FROM prata.entregas;

-- Executa o pipeline completo (bronze -> prata -> ouro)
CALL controle.sp_executar_pipeline();

SELECT * FROM ouro.mv_painel_executivo;
SELECT * FROM controle.fn_checagens_qualidade();
