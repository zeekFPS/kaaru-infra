# Kaaru — QR codes dynamiques sur Azure

**Projet Cloud Computing — JUNIA ISEN, 5e année**
Paul-Victor Delerue · Louis Thepkaisone · Quentin Larouziere
Dépôts : [kaaru-api](https://github.com/zeekFPS/kaaru-api) · [kaaru-infra](https://github.com/zeekFPS/kaaru-infra)

---

## Liens pratiques

**Application en ligne** : <https://ca-kaaru-api.gentlebeach-22001faa.francecentral.azurecontainerapps.io>

**Code de l'application** : <https://github.com/zeekFPS/kaaru-api>

**Infrastructure** : <https://github.com/zeekFPS/kaaru-infra>

**Ce rapport** : <https://github.com/zeekFPS/kaaru-infra/blob/main/docs/rapport.md>

Les deux dépôts sont publics : le lien suffit pour les consulter, aucun accès à demander.

## 1. Contexte et objectifs

Un QR code encode une URL, une fois pour toutes. Une page qui change d'adresse,
une campagne qui se termine, une faute dans le lien : il faut réimprimer. Sur
une affiche, un flyer ou un emballage, cela signifie refaire le support.

Kaaru part de ce constat. L'application génère un QR **personnalisable**
(couleurs, formes, dégradé, logo, bandeau) qui n'encode pas la destination mais
un **lien court** que le service contrôle. La destination devient une donnée
modifiable, et chaque scan est compté.

Objectifs du projet :

1. livrer une application fonctionnelle et accessible publiquement ;
2. la déployer entièrement par IaC, avec état distant verrouillé ;
3. respecter les exigences de la session : deux stockages, deux composants de
   calcul, réseau filtré, identités managées, supervision avec alertes ;
4. justifier chaque choix face aux alternatives.

## 2. Vue d'ensemble de l'architecture

![Architecture](diagrams/architecture.png)

Trois idées structurent la conception.

**Le QR est vérifié, pas supposé.** Le rendu se fait côté serveur (segno +
Pillow) puis l'image produite est **décodée** (pyzbar) avant d'être renvoyée. Si
elle ne se décode pas à pleine résolution *et* à 300 px — la taille d'une capture
de téléphone — la création est refusée avec un code 422. Le contraste WCAG est
calculé, dégradé inclus, avec un seuil de 4.5:1. Un style illisible n'est jamais
livré : c'est une propriété testée en CI, pas une intention.

**Le chemin chaud est séparé du chemin froid.** Une redirection doit répondre en
quelques millisecondes, même si une affiche génère des milliers de scans. Aussi
`GET /r/{slug}` ne fait que deux choses : résoudre le lien et déposer un message
dans une file. L'agrégation des statistiques est le travail d'un job séparé.

**Aucun secret.** Pas de clé de stockage (elle est désactivée sur le compte),
pas de mot de passe de registre, pas de chaîne de connexion. Deux identités
managées portent des droits différents, appliqués par RBAC.

### Captures de l'application

![Bibliothèque des liens](captures/prod-accueil.png)

*La page d'entrée servie par l'infrastructure déployée. Chaque ligne ouvre la
fiche du lien : QR code, adresse courte, destination modifiable et scans des
quatorze derniers jours.*

![Éditeur avec dégradé](captures/prod-editeur.png)

*L'éditeur. L'aperçu vient de `/api/preview` : c'est le fichier exact qui sera
téléchargé, dégradé compris. Le navigateur n'imprime plus une seconde fois ce
que le serveur a déjà dessiné.*

![Fiche d'un lien](captures/prod-lien.png)

*La fiche : le QR imprimé reste valable puisque seule la destination change.
Les scans sont comptés par le worker toutes les deux minutes ; ici une visite,
un scan.*


### Options envisagées

| Option | Verdict | Raison |
| --- | --- | --- |
| Application monolithique avec statistiques synchrones | Écartée | Chaque scan devient une écriture en base : la latence de redirection suit le débit de stockage |
| Base relationnelle (PostgreSQL flexible) | Écartée | Coût fixe mensuel et administration pour un volume de quelques milliers de lignes |
| Cosmos DB | Écartée | Dimensionnement en RU à calibrer, coût supérieur, aucun besoin de distribution mondiale |
| App Service | Écartée | Pas de facturation à la seconde, scale-to-zero impossible sur le palier gratuit |
| AKS | Écartée | Un cluster Kubernetes pour deux conteneurs est un coût et une charge d'exploitation sans contrepartie |
| Fonctions Azure pour le worker | Écartée | Même image que l'API, un seul artefact à maintenir et à construire |

## 3. Conception du stockage

| Usage | Service | Niveau d'accès | Justification |
| --- | --- | --- | --- |
| Liens courts (`links`) | Table Storage | Privé, RBAC | Accès par clé (slug), pas de jointure, coût au Go et à l'opération |
| Compteurs (`scanstats`) | Table Storage | Privé, RBAC (écriture : worker seul) | Une ligne par lien et par jour : pas de contention sur une ligne unique |
| Événements de scan (`scan-events`) | Queue Storage | Privé, RBAC | Découple la redirection du calcul, absorbe les pics |
| Logos | Blob (conteneur `logos`) | Privé | Objet binaire, 2 Mo maximum, type contrôlé |
| Exports (`exports`) | Blob (conteneur `exports`) | Privé | Régénérables, purgés automatiquement |

**Réplication : LRS.** Trois copies synchrones dans un seul centre de données
de France Central. Le choix se justifie par la nature des données : un lien
perdu se recrée en une requête, un logo se retéléverse. GRS ou ZRS doubleraient
le coût pour une disponibilité géographique dont un projet de cours n'a pas
l'usage, et ZRS n'est pas disponible partout.

**Cycle de vie.** Une règle supprime les objets du conteneur `exports` après
30 jours sans modification ; la suppression réversible des blobs est réglée à
7 jours. Les logos ne sont pas purgés : ils appartiennent à un lien vivant.

**Niveaux d'accès.** Aucun conteneur public, aucun accès anonyme. La clé
partagée du compte est désactivée (`shared_access_key_enabled = false`), ce qui
rend l'identité managée obligatoire pour toute opération de données.

**Pare-feu.** Le compte refuse par défaut (`default_action = "Deny"`) et
n'accepte que le sous-réseau applicatif, via son service endpoint
`Microsoft.Storage`. Les appels de plan de contrôle (Terraform) ne sont pas
concernés par ces règles, ce qui permet de créer les tables sans clé.

## 4. Conception du calcul

| Composant | Rôle | Dimensionnement | Mise à l'échelle |
| --- | --- | --- | --- |
| Container App `ca-kaaru-api` | HTTP public : éditeur, API, redirection | 0,5 vCPU / 1 GiB | 0 à 3 réplicas, sur requêtes HTTP concurrentes |
| Container App Job `job-kaaru-stats` | Agrégation des scans | 0,25 vCPU / 0,5 GiB | Passage planifié toutes les 2 minutes, `WORKER_RUN_ONCE=1` |

Les deux composants partagent la même image Docker : ce qui change est la
commande (`uvicorn` contre `python -m app.worker`). Un seul artefact à
construire, une seule version à faire évoluer.

**Le scale-to-zero est le levier de coût.** `min_replicas = 0` : sans trafic, le
service ne coûte rien. Le prix de ce choix est un démarrage à froid de quelques
secondes sur la première requête, acceptable pour un service de redirection dont
les scans sont regroupés.

**Pourquoi un job planifié plutôt qu'un déclencheur d'événement ?** Le scaler
KEDA `azure-queue` exige une chaîne de connexion de stockage. L'utiliser
obligerait à réintroduire un secret dans Key Vault, puis à le référencer dans la
configuration du job : exactement ce que l'architecture sans secret cherche à
éviter. Un job toutes les deux minutes consomme moins qu'un secret stocké, et
les statistiques tolèrent un délai de deux minutes. La variante KEDA est décrite
dans `docs/architecture.md` pour la suite.

## 5. Conception du réseau

![Réseau](diagrams/network.png)

**Plan d'adressage**

| Ressource | Plage | Rôle |
| --- | --- | --- |
| `vnet-kaaru` | 10.42.0.0/16 | Réseau virtuel du projet |
| `snet-apps` | 10.42.0.0/23 (512 adresses) | Délégué à `Microsoft.App/environments` ; porte l'environnement Container Apps |
| `snet-data` | 10.42.8.0/24 (256 adresses) | Réservé aux points de terminaison privés de stockage |

Un /23 pour `snet-apps` parce que Container Apps consomme une adresse par
réplica et par IP d'infrastructure : un /24 serait trop juste si la charge
monte. Un /24 pour `snet-data`, largement suffisant pour quatre points de
terminaison privés.

**Point d'entrée public.** L'ingress externe du Container App expose un nom DNS
public et répartit le trafic entre les réplicas. Aucun équilibreur de charge à
provisionner : la couche L4 d'Azure Load Balancer ne peut pas cibler des
conteneurs sans IP stable, et une passerelle applicative coûterait à elle seule
plus que tout le reste de l'architecture. Le compromis est assumé et documenté
en section 9.

**Règles NSG — `nsg-kaaru-apps`**

| Priorité | Sens | Port | Source → Destination | Décision | Justification |
| --- | --- | --- | --- | --- | --- |
| 100 | Entrant | 443 | Internet → `*` | Autoriser | Seul trafic légitime : HTTPS public |
| 4096 | Entrant | `*` | `*` → `*` | Refuser | Tout le reste est fermé |
| 100 | Sortant | 443 | `*` → `Storage` | Autoriser | Lecture/écriture des tables, files et blobs |
| 110 | Sortant | 443 | `*` → `AzureContainerRegistry` | Autoriser | Tirage de l'image |
| 120 | Sortant | 53 | `*` → `AzureDNS` | Autoriser | Résolution de noms |
| 130 | Sortant | 443 | `*` → `Internet` | Autoriser | Appels de plateforme (sondes, télémétrie) et points de terminaison Azure |
| 140 | Sortant | 123 (UDP) | `*` → `Internet` | Autoriser | Synchronisation d'horloge, sans laquelle les jetons AAD dérivent |
| 4096 | Sortant | `*` | `*` → `*` | Refuser | Aucune sortie non nommée |

**Règles NSG — `nsg-kaaru-data`**

| Priorité | Sens | Port | Source → Destination | Décision |
| --- | --- | --- | --- | --- |
| 100 | Entrant | 443 | `10.42.0.0/23` → `*` | Autoriser |
| 4096 | Entrant | `*` | Internet → `*` | Refuser |

**Flux de communication.** Le navigateur charge l'éditeur et appelle l'API en
HTTPS. Le téléphone appelle `/r/{slug}` et reçoit un 302. L'API joint le compte
de stockage par le service endpoint (le trafic reste sur le réseau Azure) et
n'atteint jamais Internet pour lire une table. Aucun flux entrant vers
`snet-data` ne vient d'Internet.

## 6. Ingénierie Cloud Native

**Organisation de l'infrastructure.** Un module Terraform par domaine, appelés
depuis `envs/prod` :

```
infra/
├── modules/
│   ├── network/          VNet, sous-réseaux, deux NSG
│   ├── storage/          compte, conteneurs, tables, file, cycle de vie
│   ├── security/         identités managées, RBAC, Key Vault
│   ├── compute/          ACR, environnement, Container App, job
│   ├── observability/    Log Analytics, Application Insights
│   ├── alerting/         4 alertes, budget, tableau de bord
│   └── governance/       définition et attribution de stratégie
├── envs/prod/            variables, tfvars, backend distant
└── docs/                 ce rapport, diagrammes, architecture
```

Un module `governance` séparé et appelé **en dernier** : la stratégie qui refuse
les ressources non taguées ne doit pas bloquer la construction de
l'infrastructure qu'elle surveille.

**État distant.** Backend `azurerm` sur un compte de stockage dédié, créé par
`scripts/bootstrap-state.sh` (seule étape manuelle, documentée). Le verrouillage
est assuré par un lease de blob natif : deux `terraform apply` simultanés ne
peuvent pas écrire l'état en même temps.

**Pipelines.** Deux workflows GitHub Actions.

| Dépôt | Pipeline | Contenu |
| --- | --- | --- |
| `kaaru-api` | `app-ci` | `ruff`, `pytest` (42 tests), construction de l'image, démarrage du conteneur et appel réel de `/health` et `/api/links` |
| `kaaru-infra` | `infra-ci` | `terraform fmt -check`, `init -backend=false`, `terraform validate` |

Le pipeline applicatif teste le QR par décodage : il installe `libzbar`, génère
des codes dans chaque forme de module, les décode à taille de capture et échoue
si l'un ne se lit plus. C'est le test qui protège la promesse du produit.

![Pipeline app-ci](captures/pipeline-app-ci.png)

*`app-ci` sur `kaaru-api` : les 42 tests et le décodage QR au vert, puis la
construction de l'image et le démarrage réel du conteneur, en 1 min 4 s. Les
deux jobs sont obligatoires : la branche `main` refuse un merge sans eux.*

![Pipeline infra-ci](captures/pipeline-infra-ci.png)

*`infra-ci` sur `kaaru-infra` : `terraform fmt -check`, `init -backend=false` et
`validate`, en 16 s. Le job ne détient aucun identifiant Azure : une CI de dépôt
public ne donne pas accès à l'abonnement, et `validate` ne le demande pas.*

La branche `main` des deux dépôts est protégée depuis le 6 décembre : une revue
approuvée, les jobs de la CI au vert, et le push direct refusé, y compris
`--force`.

**Déploiement effectué.** Le state Terraform compte 54 objets
(`terraform state list`), dont 19 ressources visibles dans le groupe
`rg-kaaru-prod` : le reste est fait d'affectations de rôle, de paramètres de
diagnostic et de règles rattachées, qui n'apparaissent pas comme ressources
autonomes dans le portail. Appliqué dans l'abonnement Azure for Students le
28 novembre 2026, état distant verrouillé dans `stkaarutff71238`.
L'API répond publiquement sur
`https://ca-kaaru-api.gentlebeach-22001faa.francecentral.azurecontainerapps.io`
(`/health` renvoie 200, version 1.1.7), l'image
`acrkaarude5b18.azurecr.io/kaaru-api:1.1.7` est tirée par identité managée, et
les exécutions du job `job-kaaru-stats` passent au vert toutes les deux minutes.
Un scan réel de bout en bout a incrémenté les compteurs de la table
`scanstats`, ce qui valide la chaîne redirection, file, worker, agrégation. Un
second scan, le 6 décembre, rend toujours 302 en 0,16 s et un slug inconnu
rend 404 ; 42 tests passent en local sur la même révision.

Le comptage des scans a d'abord été faux : le 28 novembre, la production a
compté 14 scans pour une visite, tous horodatés à la même seconde. Le worker
testait `getattr(message, "delete")` sur un `QueueMessage`, qui n'a pas cette
méthode, ne supprimait donc jamais rien, et recomptait le même événement à
chaque passage. Corrigé le 29 novembre (commit `102e037`) : un objet appelable
encapsule le client de file et supprime le message qu'il vient d'agréger. Le
détail est en section 9.

**Une seule source pour le dessin du QR.** Le navigateur ne redessine pas le
code : le formulaire envoie le style à `/api/preview` et affiche le PNG renvoyé.
L'aperçu ne peut donc pas mentir sur le fichier exporté, dégradé compris. Le
moteur de rendu (`app/qr_render.py`) calcule la matrice une fois, place le
dégradé linéaire par module et laisse les trois repères des coins strictement
carrés : ce sont eux que le décodeur cherche en premier, et les arrondir fait
perdre des téléphones en basse lumière. La zone de silence de quatre modules est
préservée. Sept tests vérifient que chaque forme reste décodable, et qu'un fond
sombre avec des modules clairs est refusé plutôt que produit.

**L'interface.** Une page éditoriale (papier crème, serif, vert profond) plutôt
qu'un tableau de bord d'outil interne : la bibliothèque est le point d'entrée, un
clic ouvre la fiche du lien, et la fiche réunit le QR, l'adresse courte, la
destination modifiable et les scans des quatorze derniers jours. Les modules
« arrondis » ont un rayon de 0,32 module : au-delà, ils deviennent des disques et
la forme ne se distingue plus des points.

**Pas de CD.** L'abonnement Student refuse ACR Tasks
(`TasksOperationsNotAllowed`), donc `az acr build` est indisponible : l'image
est construite sur un hôte x86 et poussée dans le registre avec un jeton ACR
temporaire, puis Terraform crée la révision. Un vrai pipeline CD demanderait un
fédération OIDC GitHub vers Azure, hors du périmètre facultatif du cahier des
charges.

**Stratégie de branches.** `main` protégée : pas de push direct, une pull
request obligatoire, le statut du pipeline exigé avant fusion. Les commits
suivent une convention lisible (`feat:`, `fix:`, `test:`, `ci:`, `docs:`),
séparés par domaine plutôt qu'un commit unique.

**12-Factor.** Application directe, pas théorique :

| Facteur | Application |
| --- | --- |
| III. Configuration | Tout par variables d'environnement (`STORE_BACKEND`, `STORAGE_ACCOUNT_URL`, `PUBLIC_BASE_URL`) ; aucun fichier de config par environnement dans l'image |
| IV. Services de support | Stockage et file traités comme des ressources attachées, substituables (backend mémoire en test, Azure en production) |
| VI. Processus | API et worker sans état ; l'état vit dans les tables |
| VII. Port binding | Uvicorn expose 8000, le conteneur ne dépend d'aucun serveur externe |
| VIII. Concurrence | Deux processus de types différents (HTTP et batch), mis à l'échelle séparément |
| IX. Jetabilité | `min_replicas = 0`, arrêt sur SIGTERM géré par le worker |
| XI. Logs | Sortie standard, collectée par Log Analytics ; aucun fichier de log |
| XII. Processus d'administration | Amorçage et migrations par script idempotent, exécuté comme tâche ponctuelle |

## 7. Sécurité, gouvernance et supervision

**Identités et permissions.** Deux identités affectées par l'utilisateur, deux
jeux de droits disjoints :

| Principal | Portée | Rôle |
| --- | --- | --- |
| API | Table `links` | Storage Table Data Contributor |
| API | Table `scanstats` | Storage Table Data Reader |
| API | Blobs du compte | Storage Blob Data Contributor |
| API | File `scan-events` | Storage Queue Data Message Sender |
| API | Key Vault | Key Vault Secrets User |
| Worker | Table `scanstats` | Storage Table Data Contributor |
| Worker | File `scan-events` | Storage Queue Data Message Processor |
| Worker | Key Vault | Key Vault Secrets User |
| API et worker | ACR | AcrPull |
| Opérateur | Compte de stockage | Blob, Queue et Table Data Contributor |

Les deux premières lignes valent pour l'identité `id-kaaru-api`, les trois
suivantes pour `id-kaaru-worker`. L'opérateur est l'identité de déploiement :
Terraform lit le plan de données à chaque `plan`, ces droits ne sont pas inclus
dans le rôle Owner.

L'API ne peut pas écrire les compteurs, le worker ne peut pas modifier un lien,
ni l'un ni l'autre ne peut lire une clé de compte : elle n'existe pas.

**Gestion des secrets.** Le projet n'en a aucun. Pas de clé de stockage
(désactivée), pas d'identifiant de registre (tirage par identité), pas de chaîne
de connexion. Key Vault est tout de même provisionné, en mode RBAC, avec purge
protection et journalisation d'audit : il est prêt à recevoir un secret futur,
et son accès est déjà restreint au sous-réseau applicatif. C'est un choix
explicite, pas un oubli : un coffre vide est préférable à un secret inutile.

**Historique Git.** Une recherche des motifs usuels (`AccountKey=`, jetons
`SharedAccessSignature`, clés privées, jetons de plateforme) sur toutes les
révisions des deux dépôts ne renvoie rien. Une chaîne de connexion de
l'émulateur Azurite, qui ne contient que la clé publique de développement
publiée par Microsoft, figurait dans d'anciens commits de `kaaru-api` : elle a
été purgée de l'historique plutôt que laissée avec une explication.

**Tags et stratégie.** Chaque ressource porte `owner`, `project` et
`environment`, plus `course` et `managed_by`. Une définition de stratégie
personnalisée (`deny`) refuse la création de toute ressource du groupe qui ne
porte pas les trois tags obligatoires. Les types qui ne supportent pas les tags
(sous-réseaux, règles NSG, tables, files, affectations de rôles) sont exclus
explicitement, sans quoi la stratégie bloquerait sa propre infrastructure.

**Alertes.** Quatre signaux, quatre questions :

| Alerte | Condition | Sévérité |
| --- | --- | --- |
| `alert-kaaru-5xx` | Plus de 5 réponses 5xx en 5 min | 2 |
| `alert-kaaru-latence` | Temps de réponse moyen > 2 s sur 5 min | 3 |
| `alert-kaaru-redemarrages` | Plus de 3 redémarrages en 15 min | 2 |
| `budget-kaaru` | 50 %, 80 % (réel) et 100 % (prévu) de 15 €/mois | information |

Les trois premières sont des alertes métriques sur le Container App, la
quatrième surveille la dépense avant qu'elle ne devienne un problème.

![Règles d'alerte dans le portail](captures/alertes-kaaru.jpg)

*Les trois règles telles qu'elles apparaissent dans le portail, toutes activées
sur `ca-kaaru-api` : `Requests > 5`, `ResponseTime > 2000` et `RestartCount > 3`,
en gravité 2 et 3.*

**Tableau de bord.** Le dashboard Azure Portal `dash-kaaru` réunit six courbes
sur deux lignes (requêtes, temps de réponse, redémarrages, réplicas, CPU,
mémoire) et deux blocs écrits : le contexte de production en tête, la marche à
suivre quand une alerte tombe en pied. Sa définition est versionnée dans le
dépôt (`docs/dashboards/dash-kaaru.json`) et se recharge avec le bouton
*Charger* du portail.

![Tableau de bord dash-kaaru](captures/tableau-de-bord.jpg)

*`dash-kaaru` au 6 décembre 2026, en plein écran. Requêtes, temps de réponse et
redémarrages sur la première ligne, réplicas, CPU et mémoire sur la seconde, le
bandeau de contexte au-dessus et la conduite à tenir en dessous. Les valeurs
affichées sont celles de la production : 47 requêtes sur 24 h, temps de réponse
moyen 180 ms, mémoire à 6 %.*

**Vérifié sur l'abonnement, pas seulement dans le code.** Les trois règles et le
budget ont été relus avec `az` le 6 décembre : les alertes sont actives, elles
déclenchent le groupe d'action `ag-kaaru` abonné à l'adresse de l'équipe, et le
budget de 15 € court depuis le 1er novembre avec ses trois seuils. Le tableau de
bord répond aussi bien dans le portail que par l'API, avec ses tuiles de
requêtes et de latence branchées sur le Container App.

## 8. Analyse des coûts

Tarifs relevés le 25 novembre 2026 via l'API publique des prix Azure
(`prices.azure.com`, devise EUR, région `francecentral`) :

| Poste | Prix unitaire | Volume estimé | Coût mensuel |
| --- | --- | --- | --- |
| ACR Basic | 0,1496 €/jour | 30 jours | 4,49 € |
| Blob chaud LRS | 0,0165 €/Go/mois | 1 Go | 0,02 € |
| Tables LRS | 0,0505 €/Go/mois | 0,2 Go | 0,01 € |
| Opérations tables/files | 0,0003 €/10 000 | ~200 000 opérations | 0,01 € |
| Log Analytics ingestion | 2,4777 €/Go | 0,3 Go | 0,74 € |
| Container Apps | facturation à la seconde d'usage actif | ~50 h/mois, 0 réplica au repos | 1 à 2 € |
| **Total** | | | **≈ 6,30 €/mois** |

Le poste dominant est le registre d'images, pas le calcul ni le stockage. C'est
la conséquence directe du scale-to-zero : le service ne coûte rien quand il ne
sert personne. Passer l'ACR en Standard quadruplerait la facture sans bénéfice
pour un seul dépôt d'images.

Les tarifs Container Apps ne sont pas exposés par l'API pour ce filtre de
région ; la ligne correspondante est un ordre de grandeur, à confirmer sur la
calculatrice Azure avant tout engagement.

**Ce que la facture dit réellement.** L'estimation ci-dessus est un plafond
théorique. Dans le portail, au 6 décembre 2026, le coût réel du groupe
`rg-kaaru-prod` est de **0,84 €** pour le mois en cours et la prévision de fin
de mois est de **4,14 €**, pour un budget fixé à 15 €. L'écart avec les 6,30 €
vient du calcul : l'estimation suppose 50 h d'usage actif par mois, alors que le
service est resté à zéro réplica la plupart du temps. Les 0,84 € sont
intégralement le registre d'images (`acrkaarude5b18`), tout le reste est sous le
centime.

![Analyse du coût dans le portail](captures/couts-azure.jpg)

*Analyse du coût, groupe `rg-kaaru-prod`, 6 décembre 2026 : 0,84 € réels,
4,14 € prévus, budget de 15 € en pointillés. Le registre pèse 0,84 €, le
stockage et Log Analytics restent sous le centime.*

## 9. Limites et enseignements

**Ce qui n'a pas été fait.**

- **Une seule région, un seul environnement.** Tout est déployé en
  `francecentral`, sans environnement `dev` : Azure for Students limite les
  types de ressources et un second environnement n'apporterait aucune preuve
  supplémentaire.
- **Pas de points de terminaison privés.** `snet-data` est réservé et filtré,
  mais le stockage reste joignable depuis le sous-réseau applicatif par service
  endpoint. Un point de terminaison privé avec zone DNS privée serait la suite
  logique ; il ajoute trois ressources payantes et une zone à maintenir.
- **Pas d'authentification utilisateur.** Toute personne disposant de l'URL de
  l'API peut créer un lien. Un jeton d'administration ou un quota par IP serait
  nécessaire avant une mise en service réelle.
- **Worker non strictement idempotent.** Un message relivré après un timeout
  peut incrémenter un compteur deux fois. La correction est d'utiliser
  l'identifiant de message comme clé de ligne.
- **Exports SVG sans logo ni bandeau** : le vectoriel ne porte pas le raster.

**Difficultés rencontrées, et ce qu'elles ont appris.**

1. *Les trois hôtes du stockage Azure.* Brancher `TableClient` sur l'URL Blob
   compile et échoue à la première requête : `*.blob.*`, `*.table.*` et
   `*.queue.*` sont trois services distincts. Détecté en testant contre
   l'émulateur Azurite, corrigé avant livraison.
2. *Table Storage et clé désactivée.* Les ressources Terraform `azurerm_storage_table`
   passent par le plan de données et exigent la clé du compte. Comme la clé est
   désactivée et le pare-feu fermé, la création passe par le plan de contrôle
   ARM (`azapi`). C'est le genre de conflit entre deux bonnes décisions qu'on ne
   voit qu'en lisant le SDK.
3. *Une bibliothèque cliente servie mais non montée.* L'éditeur répondait 200
   avec un aperçu vide : le script `qr-code-styling` renvoyait 404 sans erreur
   visible. Le moteur JavaScript a depuis été retiré : l'aperçu est le PNG du
   serveur, donc il ne peut plus manquer. Un test vérifie que la page ne
   réintroduit pas de rendu côté client.
4. *Le test qui ne testait pas.* La CI a d'abord échoué sur un
   `ModuleNotFoundError` invisible en local, parce que `python -m pytest` ajoute
   le répertoire courant au chemin d'importation et `pytest` non. Corrigé par
   `pythonpath = ["."]` dans la configuration du projet.
5. *Le plan de données contre le pare-feu.* Les conteneurs blob étaient créés
   par `azurerm_storage_container`, qui passe par le plan de données. Avec un
   compte sans clé et un pare-feu en refus par défaut, l'apply échouait en
   `403 AuthorizationFailure`. Les deux conteneurs sont désormais créés par
   `azapi`, comme les tables et la file : ARM reste joignable quand le plan de
   données ne l'est pas. Le provider a aussi besoin de
   `storage_use_azuread = true`, sans quoi il tente de lire les propriétés du
   compte avec une clé qui n'existe pas (`KeyBasedAuthenticationNotPermitted`).
6. *L'image ignorée par Terraform.* Le module portait un `ignore_changes` sur
   l'image, hérité d'une logique de CD. Sans pipeline qui pousse l'image,
   l'application restait sur l'image d'amorçage `helloworld` tout en affichant
   un apply réussi. Supprimé : l'image du tfvars crée la révision.
7. *Deux variables pour un même nom.* `AZURE_CLIENT_ID` était posée par la
   liste d'environnement commune puis réécrite pour le worker. Azure accepte le
   doublon et garde la dernière valeur : le job consommait l'identité de l'API
   et échouait en 403 sur la file. La variable est maintenant portée par chaque
   composant, une seule fois.
8. *HTTPS vu de l'intérieur.* Derrière l'ingress, l'application recevait des
   requêtes en `http` et construisait donc des liens courts en `http://`, que le
   QR encodait. Uvicorn ignorait `X-Forwarded-Proto` faute de
   `--forwarded-allow-ips` : corrigé dans la commande du conteneur.
9. *Le message qui revenait.* La production comptait 14 scans pour une seule
   visite, tous horodatés à la même seconde. Le worker testait
   `getattr(message, "delete")` sur un `QueueMessage`, qui n'a pas cette
   méthode : le client de file est le seul à pouvoir supprimer, en repassant le
   message reçu. Rien n'était donc supprimé, la visibilité expirait après 120 s
   et le job, planifié toutes les deux minutes, recomptait le même événement à
   chaque passage. Corrigé par un objet appelable qui encapsule le client, et
   vérifié sur la production : un scan, une visite, compteur à 1 après six
   exécutions du job. Un bug visible seulement parce que le produit était
   déployé et observé, pas seulement testé.

**Améliorations prioritaires.** Points de terminaison privés et zone DNS
associée ; jeton d'administration sur les routes d'écriture ; limitation de
débit ; clé de ligne fondée sur l'identifiant de message pour l'idempotence ;
métriques applicatives via OpenTelemetry plutôt que les seules métriques de
plateforme.

## 10. Annexes

**En un coup d'œil**

- Application déployée : https://ca-kaaru-api.gentlebeach-22001faa.francecentral.azurecontainerapps.io
- Code : https://github.com/zeekFPS/kaaru-api
- Infrastructure : https://github.com/zeekFPS/kaaru-infra
- Rapport en ligne : https://github.com/zeekFPS/kaaru-infra/blob/main/docs/rapport.md
  (version PDF : `docs/rapport.pdf` du même dépôt)

**Déployer depuis zéro**

```bash
az login
git clone https://github.com/zeekFPS/kaaru-infra && cd kaaru-infra
./scripts/bootstrap-state.sh                  # compte d'etat + backend.hcl
# une seule fois : etre Owner ne donne pas les droits data-plane du compte
az role assignment create \
  --assignee-object-id "$(az ad signed-in-user show --query id -o tsv)" \
  --assignee-principal-type User --role "Storage Blob Data Contributor" \
  --scope "$(az storage account list -g rg-kaaru-tfstate --query '[0].id' -o tsv)"
cd envs/prod
terraform init -reconfigure -backend-config=backend.hcl
terraform apply -var-file=prod.tfvars         # ~4 min, 54 objets dans le state

# image applicative : ACR Tasks est refuse sur Azure for Students
cd ../../../kaaru-api
TOKEN=$(az acr login -n <acr> --expose-token --query accessToken -o tsv)
docker login <acr>.azurecr.io -u 00000000-0000-0000-0000-000000000000 -p "$TOKEN"
docker build --platform linux/amd64 -t <acr>.azurecr.io/kaaru-api:1.0.2 .
docker push <acr>.azurecr.io/kaaru-api:1.0.2

# prod.tfvars : app_version et container_image sur 1.0.2, puis
cd ../../../kaaru-infra/envs/prod && terraform apply -var-file=prod.tfvars
```

L'opérateur reçoit aussi `Storage Blob/Queue/Table Data Contributor` sur le
compte applicatif, sur sa propre identité : Terraform lit les propriétés du
plan de données à chaque plan, et ces droits ne sont pas inclus dans Owner. Ils
ne touchent pas les identités de l'application, qui restent disjointes.

**Détruire l'infrastructure**

```bash
cd infra/envs/prod
terraform destroy -var-file=prod.tfvars
# le compte d'etat se supprime a part, une fois l'etat detruit :
az group delete --name rg-kaaru-tfstate --yes
```

**Vérifier localement sans Azure**

```bash
cd kaaru-api && docker compose up --build
# editeur : http://127.0.0.1:8000   API : http://127.0.0.1:8000/docs
```
