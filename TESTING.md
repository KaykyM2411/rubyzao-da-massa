Test Plan
---------

Prerequisites
- Docker and docker-compose installed
- (optional) k6 installed locally or use the official k6 Docker image

Start the system

1. Build and start containers:

```bash
docker-compose up --build -d
```

2. Wait until the load balancer health-check returns ready:

```bash
curl -sS http://localhost:9999/ready
# should return 'ok' (200)
```

Run k6 locally

If you have k6 installed locally:

```bash
k6 run test/k6/fraud-test.js
```

Run k6 in Docker

```bash
docker run --rm -i --network host -v $(pwd)/test/k6:/scripts loadimpact/k6 run /scripts/fraud-test.js
```

Notes
- The FAISS gem compiles native code during `docker build`. The first build may take several minutes.
- If the containers fail due to memory during build, reduce sample sizes in `api/app.rb` when loading/training data.
