# S3-compatible object storage (Silo or RustFS) on Docker.
#
#   make init                 # create .env (random password) + data dirs
#   make up                   # start the engine set in .env (ENGINE=silo|rustfs)
#   make up ENGINE=rustfs     # any target can override ENGINE inline
#   make app NAME=myapp       # bucket + its own key for one app
#   make site                 # public HTTPS via ../caddy (S3_DOMAIN in .env)
#
# Run `make` or `make help` for the full list.

SHELL := /usr/bin/env bash

-include .env

ENGINE  ?= silo
ENGINES := silo rustfs

ifeq ($(filter $(ENGINE),$(ENGINES)),)
$(error ENGINE must be one of: $(ENGINES) (got '$(ENGINE)'))
endif

OTHER        := $(filter-out $(ENGINE),$(ENGINES))
SILO_IMAGE   ?= pgsty/silo:latest
RUSTFS_IMAGE ?= rustfs/rustfs:latest
IMAGE        := $(if $(filter rustfs,$(ENGINE)),$(RUSTFS_IMAGE),$(SILO_IMAGE))
TAR_IMAGE    ?= alpine:3
DATA    := data/$(ENGINE)
COMPOSE := docker compose --profile $(ENGINE)
ALL     := docker compose --profile silo --profile rustfs
TS      := $(shell date +%F-%H%M%S)
RUNNING  = docker ps -q -f 'name=^$(ENGINE)$$' -f status=running | grep -q .
TAR      = docker run --rm -i -v "$(CURDIR)/data:/d" $(TAR_IMAGE) tar

# Scripts read these from the environment.
export ENGINE S3_ROOT_USER API_PORT CONSOLE_PORT S3_DOMAIN CONSOLE_DOMAIN CADDY_DIR SITE_NAME

# `make -C` from another project must not bring its compose settings along.
# (COMPOSE_FILE from this repo's .env is still read by docker compose itself.)
unexport COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_ENV_FILES

.DEFAULT_GOAL := help
.PHONY: help init up down restart pull update ps logs cli info \
        buckets apps app rm-app site rm-site backup restore \
        _check-env _check-other _check-running _own-data

help:
	@echo "Engine: $(ENGINE). Add ENGINE=silo|rustfs to any command to pick the other."
	@awk 'BEGIN {FS = ":.*?## "} \
	  /^##@ / {printf "\n%s\n", substr($$0, 5)} \
	  /^[a-zA-Z_-]+:.*?## / {printf "  make %-10s %s\n", $$1, $$2}' Makefile

##@ Setup

init: ## create .env (random password) and data dirs
	@if [ -f .env ]; then \
	  echo ".env already exists, not touching it"; \
	else \
	  sed -e "s|<your_generated_password_here>|$$(openssl rand -hex 24)|" \
	      -e "s|^ENGINE=.*|ENGINE=$(ENGINE)|" .env.example > .env && \
	  if [ "$$(uname -s)" = Darwin ]; then \
	    sed -i '' 's|^COMPOSE_FILE=|# COMPOSE_FILE=|' .env; \
	  fi && \
	  chmod 600 .env && echo "Created .env (ENGINE=$(ENGINE))"; \
	fi
	@mkdir -p data/silo data/rustfs backups

##@ Run

up: _check-env _check-other _own-data ## start the engine, or apply .env changes
	$(COMPOSE) up -d --wait $(ENGINE)

down: ## stop containers (data kept)
	$(ALL) down

restart: ## restart the engine
	$(COMPOSE) restart $(ENGINE)

pull: ## pull the newest image
	$(COMPOSE) pull $(ENGINE)

update: pull up ## pull and recreate the container

ps: ## container status
	$(ALL) ps

logs: ## follow logs
	$(COMPOSE) logs -f --tail=100 $(ENGINE)

cli: _check-running ## shell with mc / rc logged in as root
	@echo "Alias 'local' is logged in as root. Try: $(if $(filter silo,$(ENGINE)),mc ls local,rc bucket list local)"
	@docker exec -it $(ENGINE) sh

info: _check-running ## server, drive and usage info
	@docker exec $(ENGINE) $(if $(filter silo,$(ENGINE)),mc admin info local,rc admin info cluster local --format human)

buckets: _check-running ## list buckets
	@docker exec $(ENGINE) $(if $(filter silo,$(ENGINE)),mc ls local,rc bucket list local --format human)

##@ Apps

apps: _check-running ## list app keys
	@docker exec $(ENGINE) $(if $(filter silo,$(ENGINE)),mc admin user ls local,rc admin user ls local --format human)

app: ## bucket + its own key, prints env. NAME=myapp, RESET=1 new secret
	@[ -n "$(NAME)" ] || { echo "usage: make app NAME=<name> [RESET=1]" >&2; exit 2; }
	@$(MAKE_ENV_CHECK)
	@./scripts/app.sh add "$(NAME)" "$(RESET)"

rm-app: ## remove an app's key, bucket kept. NAME=myapp
	@[ -n "$(NAME)" ] || { echo "usage: make rm-app NAME=<name>" >&2; exit 2; }
	@$(MAKE_ENV_CHECK)
	@./scripts/app.sh rm "$(NAME)"

##@ Public access (via ../caddy)

site: _check-env ## HTTPS for S3_DOMAIN and CONSOLE_DOMAIN from .env
	@./scripts/site.sh add

rm-site: _check-env ## remove that site from Caddy
	@./scripts/site.sh rm

##@ Data

backup: _check-env ## archive data to backups/. STOP=1 stops it for a consistent copy
	@mkdir -p backups
	@if [ "$(STOP)" = 1 ]; then $(COMPOSE) stop $(ENGINE); fi
	@umask 077; f=backups/$(ENGINE)-$(TS).tar.gz; \
	  $(TAR) -czf - -C /d $(ENGINE) > $$f || { rm -f $$f; exit 1; }; \
	  echo "Saved $$f (objects, buckets, users and keys)"
	@if [ "$(STOP)" = 1 ]; then $(COMPOSE) start $(ENGINE); fi

restore: ## replace data with a backup, old data kept. FILE=backups/...tar.gz
	@[ -f "$(FILE)" ] || { echo "usage: make restore FILE=backups/$(ENGINE)-YYYY-MM-DD-HHMMSS.tar.gz" >&2; exit 2; }
	@$(MAKE_ENV_CHECK)
	@tar -tzf "$(FILE)" | head -1 | grep -q "^$(ENGINE)/" || \
	  { echo "$(FILE) is not a $(ENGINE) backup (expected top-level '$(ENGINE)/')"; exit 1; }
	@# rm (not stop): a restarted container can keep the old, renamed mount.
	$(COMPOSE) rm -sf $(ENGINE)
	@if [ -d $(DATA) ]; then mv $(DATA) $(DATA).pre-restore-$(TS) && echo "Old data kept at $(DATA).pre-restore-$(TS)"; fi
	$(TAR) -xzpf - -C /d < "$(FILE)"
	@$(call own_data,-R)
	$(COMPOSE) up -d --wait $(ENGINE)

# ---------------------------------------------------------------- internal

# Shared by _check-env and commands that must validate arguments first.
MAKE_ENV_CHECK = [ -f .env ] || { echo "Missing .env, run: make init" >&2; exit 1; }; \
  ! grep -q '<your_generated_password_here>' .env || \
  { echo "Set S3_ROOT_PASSWORD in .env (openssl rand -hex 24)" >&2; exit 1; }

_check-env:
	@$(MAKE_ENV_CHECK)

_check-other:
	@if docker ps -q -f 'name=^$(OTHER)$$' | grep -q .; then \
	  echo "$(OTHER) is running and uses the same ports. Stop it first: make down"; exit 1; \
	fi

_check-running:
	@$(RUNNING) || { echo "$(ENGINE) is not running. Start it: make up ENGINE=$(ENGINE)"; exit 1; }

# RustFS runs as uid 10001 and needs to own its data dir; Silo runs as root.
# Top dir only on every start; restore adds -R for the extracted files.
own_data = mkdir -p $(DATA) && if [ "$(ENGINE)" = rustfs ]; then \
  docker run --rm --user 0 --entrypoint chown -v "$(CURDIR)/$(DATA):/data" $(RUSTFS_IMAGE) \
  $(1) 10001:10001 /data; fi
_own-data:
	@$(call own_data,)
