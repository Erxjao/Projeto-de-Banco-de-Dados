/* =====================================================================
   PROJETO 1 - MODELAGEM DIMENSIONAL
   Script 02 - Banco de PRODUÇÃO (OLTP) - loja_producao
   ---------------------------------------------------------------------
   Executar conectado no banco: loja_producao
   Conteúdo:
     - Tabelas normalizadas do sistema de vendas (DDL + constraints)
     - Triggers de regra de negócio (preço, estoque e total da venda)
     - View de vendas detalhadas (usada no app de relatórios)
     - Massa de dados de exemplo (gerada com generate_series)
   ===================================================================== */

DROP TABLE IF EXISTS auditoria_produtos, itens_venda, vendas, formas_pagamento, vendedores,
                     clientes, produtos, categorias, lojas CASCADE;

-- ---------------------------------------------------------------------
-- 1. TABELAS (DDL)
-- ---------------------------------------------------------------------
CREATE TABLE lojas (
    id_loja     SERIAL PRIMARY KEY,
    nome        VARCHAR(80)  NOT NULL,
    cidade      VARCHAR(80)  NOT NULL,
    estado      CHAR(2)      NOT NULL
);

CREATE TABLE categorias (
    id_categoria SERIAL PRIMARY KEY,
    nome         VARCHAR(60) NOT NULL UNIQUE
);

CREATE TABLE produtos (
    id_produto   SERIAL PRIMARY KEY,
    nome         VARCHAR(120)  NOT NULL,
    marca        VARCHAR(60),
    id_categoria INT           NOT NULL REFERENCES categorias(id_categoria),
    preco_custo  NUMERIC(10,2) NOT NULL CHECK (preco_custo >= 0),
    preco_venda  NUMERIC(10,2) NOT NULL CHECK (preco_venda >= 0),
    estoque      INT           NOT NULL DEFAULT 0 CHECK (estoque >= 0),
    ativo        BOOLEAN       NOT NULL DEFAULT TRUE
);

CREATE TABLE clientes (
    id_cliente      SERIAL PRIMARY KEY,
    nome            VARCHAR(120) NOT NULL,
    cpf             CHAR(11)     NOT NULL UNIQUE,
    email           VARCHAR(120),
    sexo            CHAR(1)      CHECK (sexo IN ('M','F')),
    data_nascimento DATE,
    cidade          VARCHAR(80),
    estado          CHAR(2),
    data_cadastro   DATE         NOT NULL DEFAULT CURRENT_DATE,
    data_atualizacao TIMESTAMP                      -- preenchida pelo trigger (Aula 5)
);

CREATE TABLE vendedores (
    id_vendedor   SERIAL PRIMARY KEY,
    nome          VARCHAR(120)  NOT NULL,
    id_loja       INT           NOT NULL REFERENCES lojas(id_loja),
    data_admissao DATE          NOT NULL,
    salario       NUMERIC(10,2) NOT NULL
);

CREATE TABLE formas_pagamento (
    id_forma_pagamento SERIAL PRIMARY KEY,
    descricao          VARCHAR(40) NOT NULL UNIQUE
);

CREATE TABLE vendas (
    id_venda           SERIAL PRIMARY KEY,
    id_cliente         INT           NOT NULL REFERENCES clientes(id_cliente),
    id_vendedor        INT           NOT NULL REFERENCES vendedores(id_vendedor),
    id_loja            INT           NOT NULL REFERENCES lojas(id_loja),
    id_forma_pagamento INT           NOT NULL REFERENCES formas_pagamento(id_forma_pagamento),
    data_venda         TIMESTAMP     NOT NULL DEFAULT now(),
    status             VARCHAR(15)   NOT NULL DEFAULT 'CONCLUIDA'
                       CHECK (status IN ('CONCLUIDA','CANCELADA','PENDENTE')),
    valor_total        NUMERIC(12,2) NOT NULL DEFAULT 0
);

CREATE TABLE itens_venda (
    id_item        SERIAL PRIMARY KEY,
    id_venda       INT           NOT NULL REFERENCES vendas(id_venda),
    id_produto     INT           NOT NULL REFERENCES produtos(id_produto),
    quantidade     INT           NOT NULL CHECK (quantidade > 0),
    preco_unitario NUMERIC(10,2),
    desconto       NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (desconto >= 0)
);

-- Índices para as chaves estrangeiras mais consultadas
CREATE INDEX idx_vendas_data      ON vendas(data_venda);
CREATE INDEX idx_vendas_cliente   ON vendas(id_cliente);
CREATE INDEX idx_itens_venda      ON itens_venda(id_venda);
CREATE INDEX idx_itens_produto    ON itens_venda(id_produto);

-- ---------------------------------------------------------------------
-- 2. TRIGGERS DE REGRA DE NEGÓCIO
-- ---------------------------------------------------------------------

-- 2.1 Antes de inserir um item: preenche o preço e dá baixa no estoque
CREATE OR REPLACE FUNCTION fn_item_preco_estoque()
RETURNS TRIGGER AS $$
DECLARE
    v_estoque INT;
BEGIN
    SELECT estoque INTO v_estoque FROM produtos WHERE id_produto = NEW.id_produto FOR UPDATE;

    IF NEW.preco_unitario IS NULL THEN
        SELECT preco_venda INTO NEW.preco_unitario FROM produtos WHERE id_produto = NEW.id_produto;
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF v_estoque < NEW.quantidade THEN
            RAISE EXCEPTION 'Estoque insuficiente para o produto % (disponível: %, solicitado: %)',
                            NEW.id_produto, v_estoque, NEW.quantidade;
        END IF;
        UPDATE produtos SET estoque = estoque - NEW.quantidade WHERE id_produto = NEW.id_produto;
    ELSIF TG_OP = 'UPDATE' AND NEW.quantidade <> OLD.quantidade THEN
        IF v_estoque < (NEW.quantidade - OLD.quantidade) THEN
            RAISE EXCEPTION 'Estoque insuficiente para o produto %', NEW.id_produto;
        END IF;
        UPDATE produtos SET estoque = estoque - (NEW.quantidade - OLD.quantidade)
         WHERE id_produto = NEW.id_produto;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_item_preco_estoque
BEFORE INSERT OR UPDATE ON itens_venda
FOR EACH ROW EXECUTE FUNCTION fn_item_preco_estoque();

-- 2.2 Ao excluir um item: devolve a quantidade ao estoque
CREATE OR REPLACE FUNCTION fn_item_devolve_estoque()
RETURNS TRIGGER AS $$
BEGIN
    UPDATE produtos SET estoque = estoque + OLD.quantidade WHERE id_produto = OLD.id_produto;
    RETURN OLD;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_item_devolve_estoque
AFTER DELETE ON itens_venda
FOR EACH ROW EXECUTE FUNCTION fn_item_devolve_estoque();

-- 2.3 Depois de qualquer alteração nos itens: recalcula o total da venda
CREATE OR REPLACE FUNCTION fn_atualiza_total_venda()
RETURNS TRIGGER AS $$
DECLARE
    v_id INT := COALESCE(NEW.id_venda, OLD.id_venda);
BEGIN
    UPDATE vendas v
       SET valor_total = COALESCE((SELECT SUM(quantidade * preco_unitario - desconto)
                                     FROM itens_venda WHERE id_venda = v_id), 0)
     WHERE v.id_venda = v_id;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_atualiza_total_venda
AFTER INSERT OR UPDATE OR DELETE ON itens_venda
FOR EACH ROW EXECUTE FUNCTION fn_atualiza_total_venda();

-- 2.4 (Aula 5 - exemplo b) Registra data e hora da última atualização do cliente
CREATE OR REPLACE FUNCTION atualiza_data_hora_clientes()
RETURNS TRIGGER AS $$
BEGIN
    NEW.data_atualizacao := now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER atualiza_data_hora_clientes
BEFORE UPDATE ON clientes
FOR EACH ROW
EXECUTE FUNCTION atualiza_data_hora_clientes();

-- 2.5 (Aula 5 - exemplo c) Proíbe excluir uma venda que possui itens
CREATE OR REPLACE FUNCTION fn_impede_exclusao_venda()
RETURNS TRIGGER AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM itens_venda WHERE id_venda = OLD.id_venda) THEN
        RAISE EXCEPTION 'A venda % possui itens e não pode ser excluída. Exclua os itens primeiro ou altere o status para CANCELADA.',
                        OLD.id_venda;
    END IF;
    RETURN OLD;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_impede_exclusao_venda
BEFORE DELETE ON vendas
FOR EACH ROW
EXECUTE FUNCTION fn_impede_exclusao_venda();

-- 2.6 (Aula 5 - exemplo a) Auditoria: histórico de toda alteração de produto
CREATE TABLE auditoria_produtos (
    id_auditoria     SERIAL PRIMARY KEY,
    id_produto       INT,
    operacao         VARCHAR(10) NOT NULL,          -- INSERT / UPDATE / DELETE
    preco_antigo     NUMERIC(10,2),
    preco_novo       NUMERIC(10,2),
    estoque_antigo   INT,
    estoque_novo     INT,
    usuario          VARCHAR(60) NOT NULL DEFAULT current_user,
    data_hora        TIMESTAMP   NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION fn_auditoria_produtos()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO auditoria_produtos (id_produto, operacao, preco_novo, estoque_novo)
        VALUES (NEW.id_produto, TG_OP, NEW.preco_venda, NEW.estoque);
        RETURN NEW;
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO auditoria_produtos (id_produto, operacao, preco_antigo, preco_novo,
                                        estoque_antigo, estoque_novo)
        VALUES (NEW.id_produto, TG_OP, OLD.preco_venda, NEW.preco_venda,
                OLD.estoque, NEW.estoque);
        RETURN NEW;
    ELSE
        INSERT INTO auditoria_produtos (id_produto, operacao, preco_antigo, estoque_antigo)
        VALUES (OLD.id_produto, TG_OP, OLD.preco_venda, OLD.estoque);
        RETURN OLD;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- AFTER + FOR EACH ROW; no UPDATE só audita se o PREÇO mudou
-- (a baixa de estoque das vendas não polui o histórico)
CREATE TRIGGER trg_auditoria_produtos_ins_del
AFTER INSERT OR DELETE ON produtos
FOR EACH ROW EXECUTE FUNCTION fn_auditoria_produtos();

CREATE TRIGGER trg_auditoria_produtos_upd
AFTER UPDATE ON produtos
FOR EACH ROW
WHEN (OLD.preco_venda IS DISTINCT FROM NEW.preco_venda)
EXECUTE FUNCTION fn_auditoria_produtos();

-- ---------------------------------------------------------------------
-- 3. STORED PROCEDURES E FUNCTIONS (Aula 6)
-- ---------------------------------------------------------------------

-- 3.1 FUNCTION (retorna valor, chamada com SELECT): ticket médio de um cliente
CREATE OR REPLACE FUNCTION fn_ticket_medio_cliente (
    p_id_cliente INT
)
RETURNS NUMERIC
LANGUAGE plpgsql
AS $$
DECLARE
    v_media NUMERIC;
BEGIN
    SELECT round(avg(valor_total), 2) INTO v_media
      FROM vendas
     WHERE id_cliente = p_id_cliente
       AND status = 'CONCLUIDA';
    RETURN COALESCE(v_media, 0);
END;
$$;
-- Teste:  SELECT fn_ticket_medio_cliente(1);

-- 3.2 PROCEDURE (executa uma tarefa, chamada com CALL): registra uma venda completa
--     de 1 produto numa única chamada (os triggers cuidam de preço, estoque e total)
CREATE OR REPLACE PROCEDURE sp_registrar_venda (
    p_id_cliente         INT,
    p_id_vendedor        INT,
    p_id_forma_pagamento INT,
    p_id_produto         INT,
    p_quantidade         INT,
    p_desconto           NUMERIC DEFAULT 0
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id_venda INT;
    v_id_loja  INT;
    v_total    NUMERIC;
BEGIN
    SELECT id_loja INTO v_id_loja FROM vendedores WHERE id_vendedor = p_id_vendedor;
    IF v_id_loja IS NULL THEN
        RAISE EXCEPTION 'Vendedor % não encontrado', p_id_vendedor;
    END IF;

    INSERT INTO vendas (id_cliente, id_vendedor, id_loja, id_forma_pagamento)
    VALUES (p_id_cliente, p_id_vendedor, v_id_loja, p_id_forma_pagamento)
    RETURNING id_venda INTO v_id_venda;

    INSERT INTO itens_venda (id_venda, id_produto, quantidade, desconto)
    VALUES (v_id_venda, p_id_produto, p_quantidade, p_desconto);

    SELECT valor_total INTO v_total FROM vendas WHERE id_venda = v_id_venda;
    RAISE NOTICE 'Venda % registrada. Total: R$ %', v_id_venda, v_total;
END;
$$;
-- Teste:  CALL sp_registrar_venda(1, 1, 4, 5, 2);

-- 3.3 PROCEDURE de reajuste de preços por categoria (dispara a auditoria)
CREATE OR REPLACE PROCEDURE sp_reajustar_precos (
    p_categoria  VARCHAR,
    p_percentual NUMERIC
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_qtd INT;
BEGIN
    UPDATE produtos p
       SET preco_venda = round(preco_venda * (1 + p_percentual / 100), 2)
      FROM categorias c
     WHERE c.id_categoria = p.id_categoria
       AND c.nome = p_categoria;
    GET DIAGNOSTICS v_qtd = ROW_COUNT;
    RAISE NOTICE '% produto(s) da categoria % reajustado(s) em %', v_qtd, p_categoria, p_percentual || '%';
END;
$$;
-- Teste:  CALL sp_reajustar_precos('Games', 10);  SELECT * FROM auditoria_produtos;

-- ---------------------------------------------------------------------
-- 4. VIEWS (Aula 4)
-- ---------------------------------------------------------------------

-- 4.1 View SIMPLES (uma única consulta, sem join): clientes de Goiás
CREATE OR REPLACE VIEW vw_clientes_go AS
SELECT *
  FROM clientes
 WHERE estado IN ('GO');

-- 4.2 View COMPLEXA - vendas com todos os nomes já "joinados"
CREATE OR REPLACE VIEW vw_vendas_detalhadas AS
SELECT v.id_venda,
       v.data_venda::date          AS data_venda,
       v.status,
       c.nome                      AS cliente,
       c.estado                    AS uf_cliente,
       ve.nome                     AS vendedor,
       l.nome                      AS loja,
       fp.descricao                AS forma_pagamento,
       p.nome                      AS produto,
       ca.nome                     AS categoria,
       iv.quantidade,
       iv.preco_unitario,
       iv.desconto,
       (iv.quantidade * iv.preco_unitario - iv.desconto) AS valor_item
  FROM vendas v
  JOIN clientes         c  ON c.id_cliente          = v.id_cliente
  JOIN vendedores       ve ON ve.id_vendedor        = v.id_vendedor
  JOIN lojas            l  ON l.id_loja             = v.id_loja
  JOIN formas_pagamento fp ON fp.id_forma_pagamento = v.id_forma_pagamento
  JOIN itens_venda      iv ON iv.id_venda           = v.id_venda
  JOIN produtos         p  ON p.id_produto          = iv.id_produto
  JOIN categorias       ca ON ca.id_categoria       = p.id_categoria;

-- ---------------------------------------------------------------------
-- 4.3 View MATERIALIZADA: total vendido por categoria (mesmo exemplo da aula)
--     Atualizar com: REFRESH MATERIALIZED VIEW vw_vendas_por_categoria;
CREATE MATERIALIZED VIEW vw_vendas_por_categoria AS
SELECT ca.nome                                         AS categoria,
       SUM(iv.quantidade * iv.preco_unitario - iv.desconto) AS total_vendas
  FROM itens_venda iv
 INNER JOIN produtos   p  ON p.id_produto    = iv.id_produto
 INNER JOIN categorias ca ON ca.id_categoria = p.id_categoria
 GROUP BY ca.nome
WITH NO DATA;

-- ---------------------------------------------------------------------
-- 5. MASSA DE DADOS (DML)
-- ---------------------------------------------------------------------
SELECT setseed(0.42);   -- deixa o random() reproduzível

INSERT INTO lojas (nome, cidade, estado) VALUES
 ('Loja Centro',        'Goiânia',        'GO'),
 ('Loja Shopping Sul',  'São Paulo',      'SP'),
 ('Loja Beira-Mar',     'Fortaleza',      'CE'),
 ('Loja Online',        'Belo Horizonte', 'MG');

INSERT INTO categorias (nome) VALUES
 ('Informática'), ('Celulares'), ('Eletrodomésticos'), ('Games'), ('Acessórios'), ('Áudio');

INSERT INTO produtos (nome, marca, id_categoria, preco_custo, preco_venda, estoque) VALUES
 ('Notebook 15" i5 8GB',        'Lenovo',   1, 2600.00, 3499.90, 400),
 ('Notebook 14" Ryzen 7 16GB',  'Asus',     1, 3500.00, 4599.00, 400),
 ('Monitor 24" Full HD',        'LG',       1,  550.00,  799.90, 400),
 ('Teclado Mecânico RGB',       'Redragon', 1,  120.00,  229.90, 400),
 ('Mouse Sem Fio',              'Logitech', 1,   45.00,   99.90, 400),
 ('Smartphone 128GB',           'Samsung',  2, 1100.00, 1599.00, 400),
 ('Smartphone 256GB',           'Apple',    2, 4200.00, 5999.00, 400),
 ('Smartphone 64GB',            'Motorola', 2,  600.00,  899.00, 400),
 ('Smartwatch',                 'Xiaomi',   2,  180.00,  349.90, 400),
 ('Geladeira Frost Free 400L',  'Brastemp', 3, 2800.00, 3899.00, 400),
 ('Micro-ondas 30L',            'Electrolux',3, 450.00,  699.00, 400),
 ('Air Fryer 4L',               'Mondial',  3,  220.00,  399.90, 400),
 ('Liquidificador 1200W',       'Philips',  3,  130.00,  249.90, 400),
 ('Console de Videogame',       'Sony',     4, 3000.00, 3999.00, 400),
 ('Controle sem fio',           'Microsoft',4,  280.00,  449.00, 400),
 ('Jogo de Futebol',            'EA',       4,  180.00,  299.90, 400),
 ('Capa para Celular',          'Genérica', 5,    8.00,   39.90, 400),
 ('Carregador Turbo 25W',       'Samsung',  5,   45.00,  119.90, 400),
 ('Cabo USB-C 2m',              'Baseus',   5,   12.00,   49.90, 400),
 ('Fone Bluetooth',             'JBL',      6,  150.00,  299.00, 400),
 ('Caixa de Som Portátil',      'JBL',      6,  380.00,  649.00, 400),
 ('Soundbar 2.1',               'Samsung',  6,  700.00, 1199.00, 400);

INSERT INTO formas_pagamento (descricao) VALUES
 ('Dinheiro'), ('Cartão de Débito'), ('Cartão de Crédito'), ('PIX'), ('Boleto');

INSERT INTO vendedores (nome, id_loja, data_admissao, salario) VALUES
 ('Carlos Mendes',    1, '2021-03-01', 2800),
 ('Fernanda Souza',   1, '2022-07-15', 2600),
 ('Ricardo Lima',     2, '2020-01-10', 3100),
 ('Juliana Castro',   2, '2023-02-20', 2500),
 ('Paulo Henrique',   3, '2021-11-05', 2700),
 ('Aline Ribeiro',    3, '2022-04-18', 2600),
 ('Marcos Vinícius',  4, '2019-09-01', 3300),
 ('Beatriz Almeida',  4, '2023-08-01', 2500);

-- 60 clientes gerados combinando listas de nomes, cidades e estados
INSERT INTO clientes (nome, cpf, email, sexo, data_nascimento, cidade, estado, data_cadastro)
SELECT n.nome || ' ' || s.sobrenome,
       lpad((10000000000 + g * 7919)::text, 11, '0'),
       lower(n.nome) || '.' || lower(s.sobrenome) || g || '@email.com',
       n.sexo,
       DATE '1960-01-01' + (random() * 15000)::int,
       loc.cidade, loc.estado,
       DATE '2023-01-01' + (random() * 700)::int
  FROM generate_series(1, 60) g
  CROSS JOIN LATERAL (SELECT * FROM (VALUES
        ('Ana','F'),('Bruno','M'),('Camila','F'),('Diego','M'),('Eduarda','F'),
        ('Felipe','M'),('Gabriela','F'),('Hugo','M'),('Isabela','F'),('João','M'),
        ('Larissa','F'),('Lucas','M'),('Mariana','F'),('Natan','M'),('Patrícia','F')
     ) t(nome, sexo) OFFSET (g % 15) LIMIT 1) n
  CROSS JOIN LATERAL (SELECT * FROM (VALUES
        ('Silva'),('Santos'),('Oliveira'),('Pereira'),('Costa'),('Rodrigues'),('Martins')
     ) t(sobrenome) OFFSET (g % 7) LIMIT 1) s
  CROSS JOIN LATERAL (SELECT * FROM (VALUES
        ('Goiânia','GO'),('Anápolis','GO'),('São Paulo','SP'),('Campinas','SP'),
        ('Fortaleza','CE'),('Belo Horizonte','MG'),('Rio de Janeiro','RJ'),
        ('Curitiba','PR'),('Salvador','BA'),('Manaus','AM'),('Porto Alegre','RS')
     ) t(cidade, estado) OFFSET (g % 11) LIMIT 1) loc;

-- 600 vendas distribuídas entre 2024 e 2025
INSERT INTO vendas (id_cliente, id_vendedor, id_loja, id_forma_pagamento, data_venda, status)
SELECT c.id_cliente, ve.id_vendedor, ve.id_loja, f.id_forma_pagamento,
       TIMESTAMP '2024-01-01 09:00' + (random() * 729) * INTERVAL '1 day'
                                    + (random() * 11)  * INTERVAL '1 hour',
       CASE WHEN random() < 0.06 THEN 'CANCELADA'
            WHEN random() < 0.03 THEN 'PENDENTE'
            ELSE 'CONCLUIDA' END
  FROM generate_series(1, 600) g
  CROSS JOIN LATERAL (SELECT id_cliente FROM clientes
                      ORDER BY random() + g * 0 LIMIT 1) c
  CROSS JOIN LATERAL (SELECT id_vendedor, id_loja FROM vendedores
                      ORDER BY random() + g * 0 LIMIT 1) ve
  CROSS JOIN LATERAL (SELECT id_forma_pagamento FROM formas_pagamento
                      ORDER BY random() + g * 0 LIMIT 1) f;

-- 1 a 3 itens por venda (o trigger preenche o preço, baixa o estoque e soma o total)
INSERT INTO itens_venda (id_venda, id_produto, quantidade, desconto)
SELECT v.id_venda, p.id_produto,
       1 + (random() * 2)::int,
       CASE WHEN random() < 0.2 THEN round((random() * 50)::numeric, 2) ELSE 0 END
  FROM vendas v
  CROSS JOIN LATERAL (SELECT id_produto FROM produtos
                      ORDER BY random() + v.id_venda * 0
                      LIMIT 1 + (random() * 2)::int) p;

REFRESH MATERIALIZED VIEW vw_vendas_por_categoria;

-- Conferência rápida
SELECT 'clientes' tabela, count(*) FROM clientes UNION ALL
SELECT 'produtos', count(*) FROM produtos         UNION ALL
SELECT 'vendas',   count(*) FROM vendas           UNION ALL
SELECT 'itens',    count(*) FROM itens_venda;
