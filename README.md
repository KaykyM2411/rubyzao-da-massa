# 🏆 RubyZão da Massa — Rinha de Backend 2026

**Detecção de fraude em transações de cartão usando busca vetorial aproximada com decision tree em C.**

Score final: **3708.12** (p99=0.50ms, FP=1247, FN=0)

---

## Arquitetura

```
┌──────────┐     TCP      ┌───────────┐     TCP      ┌──────────┐
│   k6     │ ──────────▶  │  Proxy    │ ──────────▶  │  API 1   │
│ (teste)  │    port 9999 │  Rust     │   round-robin│  Ruby+C  │
└──────────┘              │  tokio    │              │  Agoo    │
                          │  2 workers│              │  port 3000│
                          └─────┬─────┘              └──────────┘
                                │                     ┌──────────┐
                                └───────────────────▶ │  API 2   │
                                    round-robin       │  Ruby+C  │
                                                      │  Agoo    │
                                                      │  port 3001│
                                                      └──────────┘
```

- **Proxy Rust** (`proxy/src/main.rs`): balanceador TCP round‑robin com `copy_bidirectional` e `TCP_NODELAY`. 2 worker threads tokio. Lê backends de env vars.
- **API Ruby + C** (`api/app.rb` + `ext/fraud_detect/fraud_detect.c`): servidor Agoo com extensão nativa em C. O hot path (parsing JSON + árvore de decisão) roda em C sem alocar objetos Ruby.

## Como a detecção funciona

### 1. O modelo

Uma **DecisionTree sklearn** com 25 nós foi treinada para aproximar o resultado do k‑NN (k=5, distância euclidiana, brute force sobre 14 dimensões). A árvore usa apenas **4 features** (as mais relevantes das 14 originais):

| feature | descrição |
|---------|-----------|
| `amount / cust_avg_amount` | razão do valor da transação sobre a média do cliente |
| `hour / 23` | hora do dia (0‑23 → 0.0‑1.0) |
| `km_from_home / max_km` | distância da residência |
| `merchant_avg_amount / max_ma` | média histórica do comerciante |

A árvore foi treinada nos 3 M de vetores de referência para replicar a decisão do k‑NN com precisão de **FP=1247, FN=0** no conjunto de teste.

### 2. Extensão C (`fraud_detect`)

O coração do sistema é a extensão nativa `ext/fraud_detect/fraud_detect.c`:

- **`read_http(fd)`** — lê requisição HTTP bruta do socket (case‑insensitive, buffer único), retorna o body
- **`score(body)`** — parseia JSON byte‑a‑byte (sem alocar objetos Ruby), extrai as 4 features, caminha pela árvore em C, retorna o score 0‑100
- **`write_resp(fd, body)`** — escreve resposta HTTP 200 com `Connection: close`, SIGPIPE bloqueado
- **`load_model(...)`** — carrega os parâmetros da árvore + constantes de normalização

Tempo médio por chamada: **~0.384µs** (score_body). Não aloca memória Ruby no hot path.

### 3. Threshold ótimo

O threshold `THRESHOLD=0.01` (aprova apenas score 0) foi determinado por varredura exaustiva de todos os thresholds 0.01‑1.00. Qualquer threshold > 0.01 adiciona falsos negativos com peso 3×, piorando o score de detecção.

## Infraestrutura

| serviço | CPU | memória | tecnologia |
|---------|-----|---------|------------|
| proxy   | 0.1 | 20 MB  | Rust tokio |
| api1    | 0.45 | 160 MB | Ruby 3.3 + C |
| api2    | 0.45 | 160 MB | Ruby 3.3 + C |
| **total** | **1.0** | **340 MB** | |

Rede: bridge. Porta: 9999.

## Como rodar

```bash
# Build e start
docker compose up --build -d

# Teste (requer k6 instalado)
k6 run test/test.js

# Resultado em test/results.json
cat test/results.json
```

## Branches

- **`main`** — código‑fonte completo
- **`submission`** — apenas arquivos necessários para execução (docker‑compose, binários, Dockerfiles)

## Resultados

| métrica | valor |
|---------|-------|
| p99 | 0.50 ms |
| p99Score | 3000 (capped) |
| FP | 1247 |
| FN | 0 |
| http_errors | 0 |
| E | 1247 |
| ε | 0.023 |
| detScore | 708.12 |
| **final** | **3708.12** |

## Stack

- **Rust** — proxy TCP tokio (multi‑thread, 2 workers)
- **Ruby 3.3** — servidor Agoo, boot, warmup
- **C (Ruby C API)** — parsing HTTP, JSON scanner, decision tree walk
- **Docker compose** — deploy bridge mode com limites de recursos
- **sklearn DecisionTree** — treino do modelo

## Licença

MIT
