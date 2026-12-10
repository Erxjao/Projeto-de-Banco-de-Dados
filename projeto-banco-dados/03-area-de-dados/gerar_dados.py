"""
Gera o arquivo dados/entregas_raw.csv simulando a exportação "crua" do
sistema da transportadora: datas em formatos diferentes, UF em minúsculo,
valores com vírgula, status escritos de jeitos diferentes, notas fora da
faixa, linhas duplicadas e campos vazios. É exatamente esse tipo de
problema que o pipeline (bronze -> prata -> ouro) precisa tratar.

Também gera 02_bronze_dados.sql (INSERTs) para quem quiser carregar a
camada bronze direto pelo DBeaver, sem Python.
"""
import csv
import random
from datetime import date, timedelta
from pathlib import Path

random.seed(2025)
PASTA = Path(__file__).parent

CLIENTES = ["Ana Silva", "Bruno Costa", "Camila Rocha", "Diego Alves", "Eduarda Lima",
            "Felipe Martins", "Gabriela Souza", "Hugo Pereira", "Isabela Santos",
            "João Lucas", "Larissa Gomes", "Mariana Dias", "Natan Ribeiro", "Patrícia Melo"]
CIDADES = [("Goiânia", "GO"), ("Anápolis", "GO"), ("São Paulo", "SP"), ("Campinas", "SP"),
           ("Rio de Janeiro", "RJ"), ("Belo Horizonte", "MG"), ("Curitiba", "PR"),
           ("Porto Alegre", "RS"), ("Salvador", "BA"), ("Fortaleza", "CE"),
           ("Recife", "PE"), ("Manaus", "AM"), ("Belém", "PA"), ("Brasília", "DF")]
# prazo médio (dias) e chance de atraso de cada transportadora
TRANSPORTADORAS = {"Rápido Log": (3, 0.08), "Correios": (6, 0.25),
                   "TransBrasil": (5, 0.15), "Entrega Já": (2, 0.30)}
UF_EXTENSO = {"GO": "Goiás", "SP": "São Paulo", "RJ": "Rio de Janeiro"}


def formata_data(d):
    """Cada sistema de origem manda a data de um jeito."""
    if d is None:
        return ""
    return random.choice([d.strftime("%Y-%m-%d"), d.strftime("%d/%m/%Y"),
                          d.strftime("%Y-%m-%d"), d.strftime("%d-%m-%Y")])


def sujar_texto(t):
    r = random.random()
    if r < 0.10:
        return "  " + t.upper() + " "
    if r < 0.20:
        return t.lower()
    return t


linhas = []
inicio = date(2025, 1, 1)
for i in range(1, 1201):
    cliente = random.choice(CLIENTES)
    cidade, uf = random.choice(CIDADES)
    transp = random.choice(list(TRANSPORTADORAS))
    prazo, chance_atraso = TRANSPORTADORAS[transp]
    # regiões mais distantes demoram mais
    if uf in ("AM", "PA", "CE", "PE", "BA"):
        prazo += 3
        chance_atraso += 0.10
    dt_pedido = inicio + timedelta(days=random.randint(0, 330))
    dt_prevista = dt_pedido + timedelta(days=prazo)
    status = "ENTREGUE"
    if random.random() < chance_atraso:
        dt_entrega = dt_prevista + timedelta(days=random.randint(1, 8))
    else:
        dt_entrega = dt_prevista - timedelta(days=random.randint(0, min(prazo - 1, 2)))
    r = random.random()
    if r < 0.05:
        status, dt_entrega = "EM TRANSITO", None
    elif r < 0.08:
        status, dt_entrega = "DEVOLVIDO", dt_entrega
    atrasou = dt_entrega is not None and dt_entrega > dt_prevista
    nota = None
    if status == "ENTREGUE" and random.random() < 0.85:
        base = 3 if atrasou else 5
        nota = max(1, min(5, base - random.choice([0, 0, 0, 1, 1, 2])))
    frete = round(random.uniform(12, 60) + (25 if uf in ("AM", "PA") else 0), 2)

    linha = {
        "id_pedido": f"PED{i:05d}",
        "cliente": sujar_texto(cliente),
        "cidade": sujar_texto(cidade),
        "uf": random.choice([uf, uf, uf, uf.lower(), UF_EXTENSO.get(uf, uf)]),
        "data_pedido": formata_data(dt_pedido),
        "data_prevista": formata_data(dt_prevista),
        "data_entrega": formata_data(dt_entrega),
        "transportadora": sujar_texto(transp),
        "valor_frete": str(frete).replace(".", ",") if random.random() < 0.4 else str(frete),
        "status": random.choice([status, status.lower(), status.title(), status + " "]),
        "avaliacao": "" if nota is None else str(nota),
    }
    # ---- problemas de qualidade propositais --------------------------
    p = random.random()
    if p < 0.02:
        linha["avaliacao"] = random.choice(["7", "0", "-1", "dez"])     # nota inválida
    elif p < 0.035:
        linha["data_pedido"] = "31/02/2025"                              # data inexistente
    elif p < 0.045:
        linha["cliente"] = ""                                            # campo obrigatório vazio
    elif p < 0.055 and dt_entrega:
        linha["data_entrega"] = formata_data(dt_pedido - timedelta(days=3))  # entrega antes do pedido
    elif p < 0.065:
        linha["valor_frete"] = "R$ " + linha["valor_frete"]              # moeda no texto
    linhas.append(linha)

    # ~4% de duplicidade (mesmo pedido reenviado, às vezes com status atualizado)
    if random.random() < 0.04:
        dup = dict(linha)
        if dup["status"].strip().upper() == "EM TRANSITO":
            dup["status"] = "ENTREGUE"
            dup["data_entrega"] = formata_data(dt_prevista)
        linhas.append(dup)

random.shuffle(linhas)

# --- CSV ---------------------------------------------------------------
(PASTA / "dados").mkdir(exist_ok=True)
with open(PASTA / "dados" / "entregas_raw.csv", "w", newline="", encoding="utf-8") as f:
    w = csv.DictWriter(f, fieldnames=list(linhas[0]), delimiter=";")
    w.writeheader()
    w.writerows(linhas)

# --- SQL (alternativa para rodar no DBeaver) ---------------------------
def q(v):
    return "NULL" if v == "" else "'" + v.replace("'", "''") + "'"

with open(PASTA / "02_bronze_dados.sql", "w", encoding="utf-8") as f:
    f.write("/* Script 02 - Carga da camada BRONZE (dados crus, gerado por gerar_dados.py)\n"
            "   Executar conectado no banco: area_dados\n"
            "   Equivale a importar dados/entregas_raw.csv. */\n\n")
    f.write("INSERT INTO bronze.entregas_raw (id_pedido, cliente, cidade, uf, data_pedido, "
            "data_prevista, data_entrega, transportadora, valor_frete, status, avaliacao, "
            "arquivo_origem) VALUES\n")
    f.write(",\n".join("(" + ", ".join(q(l[c]) for c in linhas[0]) + ", 'entregas_raw.csv')"
                       for l in linhas))
    f.write(";\n")

print(f"{len(linhas)} linhas geradas em dados/entregas_raw.csv e 02_bronze_dados.sql")
