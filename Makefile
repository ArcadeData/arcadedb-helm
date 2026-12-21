HELM ?= helm
CHART_DIR := charts/arcadedb
HELM_UNITTEST_VERSION := 0.5.2

.PHONY: help lint test-unit test-config-seed test-scale-down-leave test-backup-restore test-reuse-values test-config-keys test-integration test-integration-scale test-integration-backup test-integration-gremlin test-integration-gremlin-external test plugin-install

help:
	@echo "Targets:"
	@echo "  make lint              Run helm lint"
	@echo "  make test-unit         Run helm-unittest suites"
	@echo "  make test-config-seed  Run the config-seed init container script against sample files"
	@echo "  make test-scale-down-leave  Run the preStop script against stub API and server commands"
	@echo "  make test-backup-restore  Run the backup / restore script against stub server, S3 and sleep commands"
	@echo "  make test-reuse-values  Render the chart with the last release's values (helm upgrade --reuse-values)"
	@echo "  make test-config-keys  Check rendered -Darcadedb.* keys against the server image (needs docker)"
	@echo "  make test-integration  Run kind-based integration tests"
	@echo "  make test-integration-scale  Scale an installed 3-replica release up and down under load"
	@echo "  make test-integration-backup  Backup CronJob to S3 and restore Job"
	@echo "                         (needs a release installed against ci/backup-s3-store.yaml; see the script)"
	@echo "  make test-integration-gremlin  Gremlin on a non-default port via writePortToConfig"
	@echo "                         (needs a single-node release installed with it; see the script)"
	@echo "  make test-integration-gremlin-external  Gremlin on a port set by your own gremlin-server.yaml"
	@echo "                         (portManagedExternally; needs a single-node release installed with it)"
	@echo "  make test              All of the above"
	@echo "  make plugin-install    (Re)install helm-unittest plugin at pinned version"

lint:
	$(HELM) lint $(CHART_DIR)

# Idempotent: install or reinstall helm-unittest only if missing or version-mismatched.
plugin-install:
	@current=$$($(HELM) plugin list 2>/dev/null | awk '$$1=="unittest"{print $$2}'); \
	if [ "$$current" != "$(HELM_UNITTEST_VERSION)" ]; then \
	  $(HELM) plugin uninstall unittest 2>/dev/null || true; \
	  $(HELM) plugin install https://github.com/helm-unittest/helm-unittest --version $(HELM_UNITTEST_VERSION) --verify=false; \
	fi

test-unit: plugin-install
	$(HELM) unittest $(CHART_DIR)
	HELM=$(HELM) bash ci/check-failed-template.sh

test-config-seed:
	bash ci/test-config-seed.sh

test-scale-down-leave:
	bash ci/test-scale-down-leave.sh

test-backup-restore:
	bash ci/test-backup-restore.sh

test-reuse-values:
	HELM=$(HELM) bash ci/test-reuse-values.sh

test-config-keys:
	bash ci/check-config-keys.sh

test-integration:
	bash ci/integration-test.sh

# Not part of `make test`: it scales and restarts the installed release (needs 3
# replicas on the jvm flavor; see ci/integration-test-scale.sh).
test-integration-scale:
	bash ci/integration-test-scale.sh

# Not part of `make test`: it needs a release installed with the backup CronJob
# pointed at ci/backup-s3-store.yaml, and it upgrades it (see the script).
test-integration-backup:
	bash ci/integration-test-backup.sh

# Not part of `make test`: it needs a release installed with the Gremlin plugin on
# a non-default port (see ci/integration-test-gremlin.sh), and it upgrades it.
test-integration-gremlin:
	bash ci/integration-test-gremlin.sh

# Not part of `make test` either: it needs a release installed with
# portManagedExternally (see ci/integration-test-gremlin-external.sh), and it
# restarts and upgrades it.
test-integration-gremlin-external:
	bash ci/integration-test-gremlin-external.sh

test: lint test-unit test-config-seed test-scale-down-leave test-backup-restore test-reuse-values test-config-keys test-integration
