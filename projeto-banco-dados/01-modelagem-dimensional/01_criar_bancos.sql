/* =====================================================================
   PROJETO 1 - MODELAGEM DIMENSIONAL (PRODUÇÃO x HOMOLOGAÇÃO)
   Script 01 - Criação dos dois bancos de dados
   ---------------------------------------------------------------------
   Executar conectado no banco "postgres" (DBeaver: conexão padrão).
   ATENÇÃO: no DBeaver, CREATE DATABASE não pode rodar dentro de uma
   transação -> deixe o modo "Auto-Commit" ligado.
   ===================================================================== */

-- Banco com as tabelas de PRODUÇÃO (sistema transacional / OLTP)
CREATE DATABASE loja_producao;

-- Banco de HOMOLOGAÇÃO, apenas com a modelagem dimensional (DW / OLAP)
CREATE DATABASE loja_homologacao;
