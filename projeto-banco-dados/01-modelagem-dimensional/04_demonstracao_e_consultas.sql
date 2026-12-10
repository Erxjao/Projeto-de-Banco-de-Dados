/* =====================================================================
   PROJETO 1 - MODELAGEM DIMENSIONAL
   Script 04 - Roteiro de DEMONSTRAÇÃO para a apresentação
   ---------------------------------------------------------------------
   Parte A: executar em loja_producao   (simula o dia a dia do sistema)
   Parte C: executar em loja_producao   (um exemplo de cada aula: joins,
            subquery, CTE, views, triggers e procedures)
   Parte B: executar em loja_homologacao (mostra o DW sendo alimentado)
   ===================================================================== */

-- =========================== PARTE A ================================
-- (conectado em loja_producao)

-- Novo cliente e uma nova venda. Repare que NÃO informamos preço nem total:
-- os triggers da produção preenchem o preço, baixam o estoque e somam a venda.
INSERT INTO clientes (nome, cpf, email, sexo, data_nascimento, cidade, estado)
VALUES ('João Lucas Demonstração', '99988877766', 'joao.lucas@email.com', 'M',
        '2003-05-10', 'Goiânia', 'GO');

INSERT INTO vendas (id_cliente, id_vendedor, id_loja, id_forma_pagamento, data_venda)
VALUES ((SELECT id_cliente FROM clientes WHERE cpf = '99988877766'), 1, 1, 4, now());

INSERT INTO itens_venda (id_venda, id_produto, quantidade)
VALUES ((SELECT max(id_venda) FROM vendas), 14, 1),   -- Console
       ((SELECT max(id_venda) FROM vendas), 15, 2);   -- 2 controles

SELECT * FROM vendas ORDER BY id_venda DESC LIMIT 1;        -- total calculado pelo trigger
SELECT id_produto, nome, estoque FROM produtos WHERE id_produto IN (14, 15);

-- Teste do trigger de estoque (deve dar ERRO: estoque insuficiente)
-- INSERT INTO itens_venda (id_venda, id_produto, quantidade)
-- VALUES ((SELECT max(id_venda) FROM vendas), 1, 99999);

-- Alteração cadastral: cliente mudou de cidade
UPDATE clientes SET cidade = 'Curitiba', estado = 'PR' WHERE cpf = '99988877766';


-- =========================== PARTE B ================================
-- (conectado em loja_homologacao)

-- 1) As VIEWS já enxergam a mudança em tempo real (via postgres_fdw)
SELECT * FROM dw.vw_dim_cliente WHERE nome LIKE 'João Lucas%';

-- 2) As tabelas físicas só mudam depois da carga
SELECT * FROM dw.dim_cliente WHERE nome LIKE 'João Lucas%';   -- ainda vazio
CALL dw.sp_carga_dw();
SELECT * FROM dw.dim_cliente WHERE nome LIKE 'João Lucas%';   -- agora aparece (região Sul)
SELECT * FROM dw.log_carga ORDER BY id_log DESC;              -- auditoria via trigger

-- 3) Consultas analíticas no modelo estrela -------------------------

-- Faturamento e lucro por ano/trimestre
SELECT t.ano, t.trimestre, sum(f.valor_liquido) AS faturamento, sum(f.lucro) AS lucro
  FROM dw.fato_vendas f
  JOIN dw.dim_tempo t ON t.sk_tempo = f.sk_tempo
 GROUP BY t.ano, t.trimestre
 ORDER BY t.ano, t.trimestre;

-- Faturamento por categoria x região (pivot simples com FILTER)
SELECT p.categoria,
       sum(f.valor_liquido) FILTER (WHERE c.regiao = 'Centro-Oeste') AS centro_oeste,
       sum(f.valor_liquido) FILTER (WHERE c.regiao = 'Sudeste')      AS sudeste,
       sum(f.valor_liquido) FILTER (WHERE c.regiao = 'Nordeste')     AS nordeste,
       sum(f.valor_liquido) FILTER (WHERE c.regiao = 'Sul')          AS sul,
       sum(f.valor_liquido) FILTER (WHERE c.regiao = 'Norte')        AS norte
  FROM dw.fato_vendas f
  JOIN dw.dim_produto p ON p.sk_produto = f.sk_produto
  JOIN dw.dim_cliente c ON c.sk_cliente = f.sk_cliente
 GROUP BY p.categoria
 ORDER BY p.categoria;

-- Vendas em fim de semana x dia útil
SELECT CASE WHEN t.fim_de_semana THEN 'Fim de semana' ELSE 'Dia útil' END AS periodo,
       count(DISTINCT f.id_venda) AS vendas,
       round(avg(f.valor_liquido), 2) AS media_item
  FROM dw.fato_vendas f JOIN dw.dim_tempo t ON t.sk_tempo = f.sk_tempo
 GROUP BY 1;

-- Crescimento mês a mês (window function LAG sobre a view materializada)
SELECT ano_mes, faturamento,
       LAG(faturamento) OVER (ORDER BY ano_mes) AS mes_anterior,
       round((faturamento / LAG(faturamento) OVER (ORDER BY ano_mes) - 1) * 100, 1) AS crescimento_pct
  FROM dw.mv_resumo_mensal
 ORDER BY ano_mes;

-- Top 1 de cada categoria
SELECT * FROM dw.vw_ranking_produtos WHERE posicao_categoria = 1;

-- Ranking de vendedores 2025
SELECT * FROM dw.vw_desempenho_vendedor WHERE ano = 2025 ORDER BY faturamento DESC;


-- =========================== PARTE C ================================
-- (conectado em loja_producao)
-- Exemplos de cada assunto das aulas aplicados ao projeto

-- ---------- AULA 2 - JOINS -----------------------------------------
-- INNER JOIN: só vendedores que têm loja (cruzamento nas duas tabelas)
SELECT ve.nome AS vendedor, l.nome AS loja
  FROM vendedores ve
 INNER JOIN lojas l ON l.id_loja = ve.id_loja;

-- LEFT JOIN: TODOS os produtos, mesmo os que nunca foram vendidos
SELECT p.nome, COUNT(iv.id_item) AS vezes_vendido
  FROM produtos p
  LEFT JOIN itens_venda iv ON iv.id_produto = p.id_produto
 GROUP BY p.nome
 ORDER BY vezes_vendido;

-- FULL JOIN: clientes sem venda E vendas sem cliente (se houver)
SELECT c.nome AS cliente, v.id_venda
  FROM clientes c
  FULL JOIN vendas v ON v.id_cliente = c.id_cliente
 WHERE c.id_cliente IS NULL OR v.id_venda IS NULL;

-- CROSS JOIN: todas as combinações loja x forma de pagamento (matriz para metas)
SELECT l.nome AS loja, fp.descricao AS forma_pagamento
  FROM lojas l
 CROSS JOIN formas_pagamento fp
 ORDER BY 1, 2;

-- ---------- AULA 2/3 - SUBQUERY ------------------------------------
-- Subquery correlacionada (mesmo modelo da aula): vendas acima da média DO PRÓPRIO cliente
SELECT v.id_venda, v.id_cliente, v.valor_total
  FROM vendas v
 WHERE v.valor_total >
       (
        SELECT AVG(v2.valor_total)
          FROM vendas v2
         WHERE v2.id_cliente = v.id_cliente
       )
 ORDER BY v.id_cliente;

-- Subquery no WHERE com IN: clientes que já compraram algum produto da categoria Games
SELECT nome, cidade
  FROM clientes
 WHERE id_cliente IN (SELECT v.id_cliente
                        FROM vendas v
                        JOIN itens_venda iv ON iv.id_venda = v.id_venda
                        JOIN produtos p     ON p.id_produto = iv.id_produto
                       WHERE p.id_categoria = (SELECT id_categoria FROM categorias WHERE nome = 'Games'));

-- Subquery com agregação: categorias que faturaram acima da média das categorias
SELECT categoria, total_vendas
  FROM vw_vendas_por_categoria
 WHERE total_vendas > (SELECT AVG(total_vendas) FROM vw_vendas_por_categoria);

-- ---------- AULA 3 - CTE -------------------------------------------
-- CTE: total gasto por cliente e classificação do cliente
WITH TotalPorClienteCTE AS (
    SELECT c.id_cliente,
           c.nome,
           SUM(v.valor_total) AS total_gasto,
           COUNT(*)           AS qtd_compras
      FROM clientes c
      JOIN vendas v ON v.id_cliente = c.id_cliente
     WHERE v.status = 'CONCLUIDA'
     GROUP BY c.id_cliente, c.nome
)
SELECT *,
       CASE WHEN total_gasto >= 80000 THEN 'OURO'
            WHEN total_gasto >= 40000 THEN 'PRATA'
            ELSE 'BRONZE' END AS categoria_cliente
  FROM TotalPorClienteCTE
 ORDER BY total_gasto DESC;

-- ---------- AULA 4 - VIEWS -----------------------------------------
SELECT * FROM vw_clientes_go;                       -- view simples
SELECT * FROM vw_vendas_detalhadas LIMIT 20;        -- view complexa (vários joins)
REFRESH MATERIALIZED VIEW vw_vendas_por_categoria;  -- view materializada
SELECT * FROM vw_vendas_por_categoria ORDER BY total_vendas DESC;

-- ---------- AULA 5 - TRIGGERS --------------------------------------
-- (b) data e hora da última atualização
UPDATE clientes SET email = 'novo.email@email.com' WHERE id_cliente = 1;
SELECT id_cliente, nome, email, data_atualizacao FROM clientes WHERE id_cliente = 1;

-- (c) proibir excluir venda que tem itens -> deve dar ERRO
-- DELETE FROM vendas WHERE id_venda = 1;

-- ---------- AULA 6 - PROCEDURES / FUNCTIONS ------------------------
SELECT nome, fn_ticket_medio_cliente(id_cliente) AS ticket_medio  -- FUNCTION: chamada com SELECT
  FROM clientes ORDER BY ticket_medio DESC LIMIT 5;

CALL sp_registrar_venda(1, 1, 4, 5, 2);       -- PROCEDURE: chamada com CALL (veja o NOTICE)
CALL sp_reajustar_precos('Games', 10);        -- reajusta preços...

-- (a) ...e o trigger de auditoria grava o histórico
SELECT * FROM auditoria_produtos ORDER BY id_auditoria DESC;
