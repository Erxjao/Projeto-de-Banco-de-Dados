# Projeto Final — Banco de Dados

**Dupla:** Weslly Santos e João Lucas
**SGBD:** PostgreSQL 16 · **Ferramenta:** DBeaver · **App:** Python (Flask)

O repositório reúne as três entregas pedidas. Todas usam o mesmo cenário: uma rede de lojas de eletrônicos.

| # | Entrega | Pasta |
|---|---------|-------|
| 1 | Modelagem dimensional entre bancos (Produção x Homologação) | [`01-modelagem-dimensional`](01-modelagem-dimensional) |
| 2 | CRUD + pesquisa interativa (relatório personalizado com exportação para Excel/CSV) | [`02-app-crud-relatorios`](02-app-crud-relatorios) |
| 3 | Projeto da nova área de dados: pipeline de Engenharia de Dados (Bronze, Prata e Ouro) | [`03-area-de-dados`](03-area-de-dados) |

## Assuntos das aulas aplicados no projeto

O projeto segue o conteúdo e a sintaxe dos slides de Banco de Dados II (PostgreSQL + PL/pgSQL no DBeaver).

| Aula | Assunto | Onde está no projeto |
|------|---------|----------------------|
| 2 | Modelagem inicial | Modelo relacional da produção e modelo estrela do DW (diagramas abaixo) |
| 2 | INNER, LEFT, FULL e CROSS JOIN | `04_demonstracao_e_consultas.sql` (parte C), views do DW, `vw_vendas_detalhadas` |
| 2 e 3 | Subquery (inclusive correlacionada) | Parte C do script 04 (vendas acima da média do próprio cliente), `ouro.vw_clientes_em_risco` |
| 3 | CTE (`WITH`) | Parte C do script 04 (`TotalPorClienteCTE`), `ouro.vw_evolucao_mensal`, `prata.vw_staging_entregas` |
| **4** | **Views simples** | `vw_clientes_go` |
| **4** | **Views complexas** (joins, agregações, CTE, subquery) | `vw_vendas_detalhadas`, `dw.vw_dim_*`, `dw.vw_fato_vendas` (são elas que **alimentam o DW**), camada Ouro inteira |
| **4** | **Views materializadas** | `vw_vendas_por_categoria` (mesmo exemplo do slide), `dw.mv_resumo_mensal`, `ouro.mv_painel_executivo` |
| 5 | Trigger para registrar data e hora da atualização (exemplo b) | `atualiza_data_hora_clientes` na produção, `dw.fn_marca_atualizacao` nas dimensões |
| 5 | Trigger para proibir exclusão de pedido com itens (exemplo c) | `trg_impede_exclusao_venda` |
| 5 | Trigger de auditoria e histórico (exemplo a) | `trg_auditoria_produtos` gravando em `auditoria_produtos`, `dw.log_carga` |
| 5 | Trigger para validar dados antes da inserção | `trg_item_preco_estoque` (bloqueia venda sem estoque) |
| 5 | Triggers BEFORE/AFTER e ROW/STATEMENT | Todos os tipos aparecem (STATEMENT em `dw.fn_log_fato`) |
| 6 | Function chamada com `SELECT` | `fn_ticket_medio_cliente(id)`, funções de limpeza `prata.fn_*` |
| 6 | Procedure com parâmetros, `CALL` e `RAISE NOTICE` | `sp_registrar_venda(...)`, `sp_reajustar_precos(...)`, `dw.sp_carga_dw()`, `controle.sp_bronze_para_prata()` |

**Extras além das aulas:** índices com `EXPLAIN ANALYZE`, `GRANT`/`REVOKE` com perfis de acesso, funções de janela (`RANK`, `ROW_NUMBER`, `LAG`), `UPSERT` e integração entre bancos com `postgres_fdw`.

---

## 1. Modelagem dimensional (Produção → Homologação)

```mermaid
flowchart LR
  subgraph P[loja_producao - OLTP]
    clientes; produtos; categorias; vendedores; lojas; formas_pagamento; vendas; itens_venda
  end
  subgraph H[loja_homologacao - DW]
    O[schema origem<br/>foreign tables]
    V[VIEWS dw.vw_dim_* / vw_fato_vendas<br/>transformação]
    T[TABELAS dw.dim_* / fato_vendas]
    A[VIEWS analíticas<br/>+ materialized view]
  end
  P -- postgres_fdw --> O --> V -- "CALL dw.sp_carga_dw()" --> T --> A
```

**Modelo estrela** (grão: um item de venda):

```mermaid
erDiagram
  fato_vendas }o--|| dim_tempo : sk_tempo
  fato_vendas }o--|| dim_cliente : sk_cliente
  fato_vendas }o--|| dim_produto : sk_produto
  fato_vendas }o--|| dim_vendedor : sk_vendedor
  fato_vendas }o--|| dim_loja : sk_loja
  fato_vendas }o--|| dim_pagamento : sk_pagamento
  fato_vendas {
    int id_item PK
    int id_venda "dimensão degenerada"
    int quantidade
    numeric valor_bruto
    numeric valor_liquido
    numeric custo_total
    numeric lucro
  }
  dim_cliente { int sk_cliente PK
    int id_cliente "chave natural"
    text faixa_etaria
    text regiao }
  dim_produto { int sk_produto PK
    text categoria
    text faixa_preco }
  dim_tempo { int sk_tempo PK
    date data
    int ano
    int trimestre
    bool fim_de_semana }
```

### Como o banco de homologação é alimentado

1. **`postgres_fdw`** cria as tabelas de produção como *foreign tables* no schema `origem` da homologação. O DW não guarda cópia manual de nada.
2. **Views** (`dw.vw_dim_cliente`, `dw.vw_fato_vendas` etc.) fazem a transformação: região calculada pela UF, faixa etária, faixa de preço, lucro e exclusão das vendas canceladas. Elas mostram os dados de produção em tempo real.
3. A **procedure** `dw.sp_carga_dw()` grava o conteúdo dessas views nas tabelas físicas com chaves substitutas (*surrogate keys*). A carga é feita por *upsert* (SCD tipo 1).
4. **Triggers** registram a data de atualização das dimensões e gravam em `dw.log_carga` quantas linhas cada carga mexeu na tabela fato.

### Ordem de execução no DBeaver

| Script | Conectado em | O que faz |
|--------|--------------|-----------|
| `01_criar_bancos.sql` | `postgres` (com auto-commit ligado) | Cria `loja_producao` e `loja_homologacao` |
| `02_producao_tabelas.sql` | `loja_producao` | Cria as tabelas, os triggers, as procedures, as views e os dados (600 vendas) |
| **`03_homologacao_dimensoes_fatos.sql`** | `loja_homologacao` | **Script das dimensões e fatos** (é a entrega principal) |
| `04_demonstracao_e_consultas.sql` | Partes A e C na produção, parte B na homologação | Roteiro da apresentação, com um exemplo de cada aula na parte C |

> No script 03, ajuste o usuário e a senha do `CREATE USER MAPPING` para os do seu PostgreSQL. O padrão é `postgres/postgres`.

---

## 2. App CRUD + relatório personalizado

![Relatório personalizado](docs/relatorio.png)

- **CRUD genérico**: as telas são montadas lendo o catálogo do banco (`information_schema`/`pg_catalog`). Cada tabela de produção ganha listagem com busca e paginação, inclusão, edição e exclusão. As chaves estrangeiras aparecem como listas de seleção.
- As **regras de negócio ficam no banco**. Se alguém tentar vender mais do que tem em estoque, o trigger bloqueia e o erro aparece na tela.
- **Relatório personalizado**: o usuário escolhe o banco (produção ou DW), a tabela ou view e os campos. Também pode aplicar filtros, agregações (SUM, AVG, COUNT, MIN, MAX), ordenação e limite.
  - Exporta para **Excel (.xlsx)** e **CSV**.
  - Mostra o **SQL gerado**, o que ajuda na apresentação.
  - Proteção contra SQL injection: nomes de tabela e coluna são validados contra o catálogo e os valores vão como parâmetros. O relatório roda em `READ ONLY`.

```bash
cd 02-app-crud-relatorios
pip install -r requirements.txt
python app.py          # abre em http://localhost:5000
```

Conexão: variáveis `DB_HOST`, `DB_PORT`, `DB_USER` e `DB_PASSWORD`. O padrão é `localhost:5432` com `postgres/postgres`.

---

## 3. Área de dados: pipeline de Engenharia de Dados

**Cenário:** a loja passou a receber das transportadoras um arquivo de entregas com dados "sujos". A nova área de dados precisa ingerir, limpar e validar esse arquivo e entregar indicadores de logística confiáveis.

```mermaid
flowchart LR
  CSV[entregas_raw.csv<br/>dados sujos] -->|COPY / INSERT| B[(BRONZE<br/>tudo TEXT + lote)]
  B -->|view de staging<br/>+ funções de limpeza| S{validação}
  S -->|ok + sem duplicados| P[(PRATA<br/>tipado e com constraints)]
  S -->|motivo da rejeição| R[(prata.entregas_rejeitadas)]
  P --> O[OURO<br/>views e materialized views de KPI]
  O --> D[relatorio.html + CSVs]
  O --> BI[Analista / BI<br/>somente leitura]
```

| Problema no arquivo cru | Tratamento no banco |
|-------------------------|---------------------|
| Datas em 3 formatos e datas inexistentes (31/02) | `prata.fn_data()` converte ou rejeita |
| `"R$ 12,50"`, `"12,50"` | `prata.fn_numero()` |
| UF minúscula ou por extenso (`"go"`, `"Goiás"`) | `prata.fn_uf()` mais FK para `dim_regiao` |
| `"  JOÃO LUCAS "` | `prata.fn_texto()` (trim e initcap) |
| Nota 7, 0 ou "dez" | Rejeitada com motivo |
| Entrega antes do pedido | Rejeitada (CHECK e validação) |
| Pedido duplicado | `ROW_NUMBER()` mantém a versão mais completa |

**Resultado:** 1.252 linhas cruas viram 1.138 entregas válidas. As outras 114 (66 inválidas e 48 duplicadas) são rejeitadas com motivo e ficam auditáveis. As 6 checagens de qualidade passam, incluindo a reconciliação `bronze = prata + rejeitados`.

**Camada Ouro:** KPI por transportadora (% no prazo, nota média e NPS), ranking com score ponderado, desempenho por UF e região, evolução mensal com `LAG` e média móvel, clientes em risco de churn e painel executivo.

**Governança:** o perfil `analista_dados` só lê a camada Ouro. O perfil `engenheiro_dados` mantém o pipeline.

### Como executar

**Opção A, só DBeaver:** rode os scripts `00` a `05` em ordem. O `00` roda no banco `postgres` e os demais no `area_dados`. O `02` já traz os dados em INSERTs e o `04` executa o pipeline.

**Opção B, com orquestrador Python** (simula um Airflow):

```bash
cd 03-area-de-dados
pip install -r requirements.txt
# no DBeaver: rode 00, 01, 03 e 04 (pule o 02)
python pipeline.py     # ingere o CSV, roda o pipeline, checa a qualidade e gera saida/relatorio.html
```

`python gerar_dados.py` gera de novo o CSV e o script 02 (a semente é fixa, então o resultado é sempre o mesmo).
