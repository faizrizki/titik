.PHONY: run test vet db-up db-down api-spec

run:            ## jalankan lokal (tanpa DATABASE_URL = in-memory)
	go run ./cmd/api

test:
	go test -race ./...

vet:
	go vet ./...

db-up:
	docker compose up -d db

db-down:
	docker compose down

api-spec:       ## validasi kontrak OpenAPI (butuh npx)
	npx --yes @redocly/cli@latest lint openapi/openapi.yaml
