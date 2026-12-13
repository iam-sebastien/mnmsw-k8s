SHELL := /usr/bin/env bash

.PHONY: help test validate render policy-test

help:
	@printf '%s\n' \
	  'make test       Run local script and shell-syntax tests' \
	  'make validate   Render Kustomize manifests and run repository checks' \
	  'make render     Render and schema-check Helm charts' \
	  'make policy-test Run admission-policy fixtures against a Kubernetes API'

test:
	./tests/test.sh

validate:
	./scripts/validate.sh

render:
	./scripts/render-charts.sh

policy-test:
	./tests/policy-test.sh
