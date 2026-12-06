# Quatre signaux, quatre questions differentes :
#   1. est-ce que l'application repond ?        (redemarrages)
#   2. est-ce qu'elle repond correctement ?     (erreurs 5xx)
#   3. est-ce qu'elle repond assez vite ?       (latence)
#   4. est-ce que le budget derive ?            (depense)

resource "azurerm_monitor_action_group" "ops" {
  name                = "ag-${var.prefix}"
  resource_group_name = var.resource_group_name
  short_name          = "kaaruops"
  tags                = var.tags

  email_receiver {
    name                    = "proprietaire"
    email_address           = var.alert_email
    use_common_alert_schema = true
  }
}

# --- 1. Erreurs serveur -----------------------------------------------------
resource "azurerm_monitor_metric_alert" "http_5xx" {
  name                = "alert-${var.prefix}-5xx"
  resource_group_name = var.resource_group_name
  scopes              = [var.container_app_id]
  description         = "Plus de 5 reponses 5xx en 5 minutes : l'API echoue."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  tags                = var.tags

  criteria {
    metric_namespace = "Microsoft.App/containerApps"
    metric_name      = "Requests"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 5

    dimension {
      name     = "statusCodeCategory"
      operator = "Include"
      values   = ["5xx"]
    }
  }

  action {
    action_group_id = azurerm_monitor_action_group.ops.id
  }
}

# --- 2. Latence -------------------------------------------------------------
resource "azurerm_monitor_metric_alert" "latency" {
  name                = "alert-${var.prefix}-latence"
  resource_group_name = var.resource_group_name
  scopes              = [var.container_app_id]
  description         = "Temps de reponse moyen au-dessus de 2 s : le service ralentit."
  severity            = 3
  frequency           = "PT1M"
  window_size         = "PT5M"
  tags                = var.tags

  criteria {
    metric_namespace = "Microsoft.App/containerApps"
    metric_name      = "ResponseTime"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 2000
  }

  action {
    action_group_id = azurerm_monitor_action_group.ops.id
  }
}

# --- 3. Stabilite : redemarrages -------------------------------------------
resource "azurerm_monitor_metric_alert" "restarts" {
  name                = "alert-${var.prefix}-redemarrages"
  resource_group_name = var.resource_group_name
  scopes              = [var.container_app_id]
  description         = "Plus de 3 redemarrages en 15 minutes : conteneur instable ou sonde en echec."
  severity            = 2
  frequency           = "PT5M"
  window_size         = "PT15M"
  tags                = var.tags

  criteria {
    metric_namespace = "Microsoft.App/containerApps"
    metric_name      = "RestartCount"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 3
  }

  action {
    action_group_id = azurerm_monitor_action_group.ops.id
  }
}

# --- 4. Budget --------------------------------------------------------------
# Trois seuils sur une seule ressource : 50 %, 80 % et 100 % du plafond.
resource "azurerm_consumption_budget_resource_group" "this" {
  name              = "budget-${var.prefix}"
  resource_group_id = var.resource_group_id

  amount     = var.monthly_budget_eur
  time_grain = "Monthly"

  time_period {
    start_date = "2026-11-01T00:00:00Z"
  }

  notification {
    enabled        = true
    threshold      = 50
    operator       = "GreaterThan"
    threshold_type = "Actual"
    contact_emails = [var.alert_email]
  }

  notification {
    enabled        = true
    threshold      = 80
    operator       = "GreaterThan"
    threshold_type = "Actual"
    contact_emails = [var.alert_email]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThan"
    threshold_type = "Forecasted"
    contact_emails = [var.alert_email]
  }
}

# --- Tableau de bord --------------------------------------------------------
# Six tuiles de metriques sur deux lignes de trois (grille de 18 unites), plus un bandeau et un pied
# de page ecrits. Le schema qui rend dans le portail est MonitorChartPart avec
# les metriques dans settings.content.options.chart ; MetricsChartPart et
# queryInputs echouent sur isMdmMetricEnabled (verifie le 6 decembre 2026).
locals {
  dash_cards = [
    { key = "requests", x = 0, y = 2, metric = "Requests", display = "Requetes", agg = 1, title = "Requetes (24 h)", color = "#6366F1" },
    { key = "latence", x = 6, y = 2, metric = "ResponseTime", display = "Temps de reponse", agg = 4, title = "Temps de reponse moyen (24 h)", color = "#0EA5E9" },
    { key = "restarts", x = 12, y = 2, metric = "RestartCount", display = "Redemarrages", agg = 1, title = "Redemarrages", color = "#F97316" },
    { key = "replicas", x = 0, y = 6, metric = "Replicas", display = "Replicas", agg = 4, title = "Replicas actifs", color = "#22C55E" },
    { key = "cpu", x = 6, y = 6, metric = "CpuPercentage", display = "CPU", agg = 4, title = "CPU (%)", color = "#A855F7" },
    { key = "memoire", x = 12, y = 6, metric = "MemoryPercentage", display = "Memoire", agg = 4, title = "Memoire (%)", color = "#EC4899" },
  ]

  dash_chart_parts = {
    for c in local.dash_cards : c.key => {
      position = { x = c.x, y = c.y, rowSpan = 4, colSpan = 6 }
      metadata = {
        type   = "Extension/HubsExtension/PartType/MonitorChartPart"
        inputs = [{ name = "options", isOptional = true }, { name = "sharedTimeRange", isOptional = true }]
        settings = {
          content = {
            options = {
              chart = {
                title     = c.title
                titleKind = 2
                metrics = [{
                  resourceMetadata    = { id = var.container_app_id }
                  name                = c.metric
                  aggregationType     = c.agg
                  namespace           = "microsoft.app/containerapps"
                  metricVisualization = { displayName = c.display, color = c.color }
                }]
                visualization = {
                  chartType           = 2
                  disablePinning      = true
                  legendVisualization = { isVisible = true, position = 2, hideSubtitle = false }
                  axisVisualization   = { x = { isVisible = true, axisType = 2 }, y = { isVisible = true, axisType = 1 } }
                }
              }
            }
          }
        }
      }
    }
  }

  dash_parts = merge(
    {
      bandeau = {
        position = { x = 0, y = 0, rowSpan = 2, colSpan = 18 }
        metadata = {
          type   = "Extension/HubsExtension/PartType/MarkdownPart"
          inputs = []
          settings = {
            content = {
              settings = {
                title    = "Kaaru : supervision de production"
                subtitle = "QR codes dynamiques, rg-kaaru-prod, France Central, version 1.1.7"
                content  = "**Trois alertes actives** : erreurs 5xx, temps de reponse superieur a 2 s, redemarrages repetes. **Budget** : ${var.monthly_budget_eur} EUR par mois, seuils a 50, 80 et 100 %.\n\nApplication : https://ca-kaaru-api.gentlebeach-22001faa.francecentral.azurecontainerapps.io"
              }
            }
          }
        }
      }
      pied = {
        position = { x = 0, y = 10, rowSpan = 2, colSpan = 18 }
        metadata = {
          type   = "Extension/HubsExtension/PartType/MarkdownPart"
          inputs = []
          settings = {
            content = {
              settings = {
                title    = "Ou regarder quand une alerte tombe"
                subtitle = "Reponse a incident, projet Cloud Computing JUNIA ISEN"
                content  = "**5xx** : ouvrir les journaux du Container App, filtrer sur `statusCodeCategory = 5xx`. **Latence** : comparer `ResponseTime` a la fenetre precedente, la redirection doit rester sous 300 ms. **Redemarrages** : lire la revision active et le dernier evenement de deploiement. **Cout** : l'analyse du cout montre que le registre d'images pese plus que le calcul, qui reste a zero replica au repos."
              }
            }
          }
        }
      }
    },
    local.dash_chart_parts,
  )
}

resource "azurerm_portal_dashboard" "this" {
  name                = "dash-${var.prefix}"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = merge(var.tags, { "hidden-title" = "Kaaru : supervision de production" })

  dashboard_properties = jsonencode({
    lenses = {
      "0" = {
        order = 0
        parts = local.dash_parts
      }
    }
  })
}
