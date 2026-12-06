# kaaru-infra

- **But**: infrastructure Azure du projet Kaaru (QR codes dynamiques) décrite en Terraform, un module par domaine (README.md).

- **Où travailler**:
  - `envs/prod/main.tf` : composition des modules pour l'environnement de production.
  - `envs/prod/variables.tf` et `prod.tfvars.example` : variables et exemple de valeurs.
  - `envs/prod/outputs.tf` : sorties (dont `acr_name`) réutilisées au déploiement.
  - `docs/exploitation.md` : procédure d'astreinte.
  - `modules/` : `network`, `storage`, `security`, `compute`, `observability`, `alerting`, `governance`.
  - `modules/storage/main.tf` : compte sans clé partagée, conteneurs, tables et file `scan-events`.
  - `modules/compute/main.tf` : ACR, environnement Container Apps, API et job `stats`.
  - `scripts/bootstrap-state.sh` : création du compte de stockage d'état distant.
  - `docs/` : rapport, architecture, exploitation (`docs/build-pdf.sh` pour le PDF).
  - `.github/workflows/ci.yml` : fmt + validate sans credentials Azure.

- **Commandes utiles**:
  - `./scripts/bootstrap-state.sh` : crée le groupe et le compte d'état distant (README.md, scripts/bootstrap-state.sh).
  - `az login` : authentifie le CLI Azure, prérequis du déploiement (README.md).
  - `cd envs/prod && terraform init -reconfigure -backend-config=backend.hcl` : initialise le backend (README.md).
  - `terraform apply -var-file=prod.tfvars` : provisionne les ressources (README.md).
  - `terraform fmt -check -recursive` : vérifie le formatage (README.md, ci.yml).
  - `terraform init -backend=false` : initialise sans backend, pour la CI (ci.yml).
  - `terraform validate` : valide la configuration (README.md, ci.yml).
  - `terraform destroy -var-file=prod.tfvars` : détruit l'environnement (README.md).

- **Conventions**:
  - Un module Terraform par domaine Azure, appelés depuis `envs/prod` (README.md).
  - Toute ressource taguée `owner`, `project`, `environment` (README.md, module `governance`).
  - Aucun secret dans le dépôt: pas de clé de stockage, de mot de passe ACR ni de chaîne de connexion (README.md).
  - Terraform 1.9.8 dans la CI (ci.yml); messages de commit en français, préfixe `docs:` (git log).
  - Prérequis: `terraform >= 1.6`, `az` authentifié, abonnement Azure for Students (README.md).

- **Ne pas toucher**:
  - `envs/prod/prod.tfvars`, `envs/prod/backend.hcl` : valeurs locales, gitignorées.
  - `envs/prod/.terraform/`, `*.tfstate`, `*.tfstate.*`, `tfplan`, `*.tfplan`.
  - `docs/rapport.pdf` et `docs/captures/` : livrables générés, à régénérer via `docs/build-pdf.sh`.

- **Vérifier avant de conclure**:
  - `terraform fmt -check -recursive`, puis dans `envs/prod`: `terraform init -backend=false` et `terraform validate`.
