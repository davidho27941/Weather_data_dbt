# ---------------------------------------------------------------------------
# Crawler alerting.
#
# The crawler (weather-crawler repo, Cloud Run service) had no alert at
# all. Two outages went unnoticed because of that:
#
#   - 2026-06-01 → 2026-10-15: every request failed (CWA rejected the URL)
#     for four and a half months.
#   - 2026-11 → 2026-12: 21 failed requests on 6 separate days.
#
# Two policies, deliberately overlapping:
#
#   1. "no new observation stored"  — outcome-based. Fires whatever the
#      cause: API errors, a paused or broken scheduler, lost permissions,
#      a response that parses to nothing, CWA not publishing.
#   2. "requests failing"           — cause-based. Fires sooner and says
#      the service itself is returning errors.
#
# Both use the existing email channel.
# ---------------------------------------------------------------------------

locals {
  crawler_service = "weather-crawler-service"
}

# Counts the crawler's "Stored new/revised observation ..." log lines:
# one per observation actually written to GCS. Repeats that are skipped
# and responses stored under the fetch-time fallback name do not count.
resource "google_logging_metric" "crawler_observation_stored" {
  project = var.project
  name    = "crawler_observation_stored_count"

  description = "Observations the weather crawler wrote to GCS (one per new or revised O-A0003-001 observation)."

  filter = <<-EOT
    resource.type="cloud_run_revision"
    resource.labels.service_name="${local.crawler_service}"
    jsonPayload.message=~"^Stored (new|revised) observation"
  EOT

  metric_descriptor {
    metric_kind = "DELTA"
    value_type  = "INT64"
    unit        = "1"
  }
}

# ---------------------------------------------------------------------------
# 1. Nothing stored for 40 minutes.
#
# CWA publishes every 10 minutes and the crawler polls every 5, so a
# healthy feed stores one observation every 10 minutes. CWA is sometimes
# one slot late, which makes 20-30 minute gaps normal; 40 minutes means
# about three observations in a row are missing.
#
# Two conditions (OR) because a log-based counter can show "nothing
# happened" in two ways: no data points at all (metric absence), or data
# points whose sum is zero.
# ---------------------------------------------------------------------------

resource "google_monitoring_alert_policy" "crawler_no_new_observation" {
  project      = var.project
  display_name = "Crawler — no new observation stored for 40 min"
  combiner     = "OR"

  user_labels = {
    policy_id  = "crawler_no_new_observation"
    managed_by = "terraform"
  }

  documentation {
    mime_type = "text/markdown"
    content   = <<-EOT
      The weather crawler has not written a new observation to
      gs://${var.gcs_bucket}/weather_data/ for 40 minutes. The CWA API
      only serves the latest observation, so every missed one is gone for
      good: act now rather than later.

      Check, in this order:

      1. Is the scheduler firing?
         gcloud scheduler jobs describe weather-crawler-weather-10min --location=${var.region} --format='value(state,lastAttemptTime,status.code)'
      2. Is the service answering, and with what?
         gcloud logging read 'resource.type="cloud_run_revision" AND resource.labels.service_name="${local.crawler_service}" AND (httpRequest.status>=400 OR severity>=WARNING)' --freshness=1h --limit=20
      3. Is it fetching but only seeing repeats ("Skipped duplicate")?
         Then CWA has stopped publishing; nothing to fix on our side.
      4. "No parseable observation time" in the logs means CWA changed
         the payload: responses are still saved under fetch-time names.

      Runbook: docs/runbook.md §1.
    EOT
  }

  conditions {
    display_name = "crawler_observation_stored_count absent for 40 min"

    condition_absent {
      filter = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.crawler_observation_stored.name}\" AND resource.type=\"cloud_run_revision\""

      aggregations {
        alignment_period     = "600s"
        per_series_aligner   = "ALIGN_SUM"
        cross_series_reducer = "REDUCE_SUM"
      }

      duration = "2400s"

      trigger {
        count = 1
      }
    }
  }

  conditions {
    display_name = "crawler_observation_stored_count = 0 over 40 min"

    condition_threshold {
      filter = "metric.type=\"logging.googleapis.com/user/${google_logging_metric.crawler_observation_stored.name}\" AND resource.type=\"cloud_run_revision\""

      aggregations {
        alignment_period     = "2400s"
        per_series_aligner   = "ALIGN_SUM"
        cross_series_reducer = "REDUCE_SUM"
      }

      comparison      = "COMPARISON_LT"
      threshold_value = 1
      duration        = "0s"

      trigger {
        count = 1
      }
    }
  }

  notification_channels = [
    google_monitoring_notification_channel.email.name,
  ]

  alert_strategy {
    auto_close = "86400s"
  }
}

# ---------------------------------------------------------------------------
# 2. Requests failing.
#
# Three or more non-2xx responses inside 10 minutes. The crawler is called
# every 5 minutes and Cloud Scheduler retries a failed call up to twice,
# so a 10-minute window holds two scheduled fetches: reaching three
# failures means at least one fetch failed again on retry. One isolated
# error that succeeds on retry stays quiet.
#
# Counts every non-2xx class, not just 5xx: a 403 from a lost invoker
# permission never reaches the container but is just as much an outage.
# Covers all three endpoints of the service.
# ---------------------------------------------------------------------------

resource "google_monitoring_alert_policy" "crawler_requests_failing" {
  project      = var.project
  display_name = "Crawler — requests failing"
  combiner     = "OR"

  user_labels = {
    policy_id  = "crawler_requests_failing"
    managed_by = "terraform"
  }

  documentation {
    mime_type = "text/markdown"
    content   = <<-EOT
      ${local.crawler_service} returned 3 or more non-2xx responses within
      10 minutes, i.e. failures that a retry did not clear.

      A 500 is either the CWA API failing (the crawler retries 5 times,
      then gives up) or the GCS upload failing; the service log says which:

        gcloud logging read 'resource.type="cloud_run_revision" AND resource.labels.service_name="${local.crawler_service}" AND (httpRequest.status>=400 OR severity>=WARNING)' --freshness=1h --limit=30

      A 401/403 means the scheduler's invoker permission or the CWA token
      (Secret Manager: codis-api-token) needs attention.

      Runbook: docs/runbook.md §1.
    EOT
  }

  conditions {
    display_name = "request_count{response_code_class!=2xx} >= 3 in 10 min"

    condition_threshold {
      filter = <<-EOT
        metric.type="run.googleapis.com/request_count"
        AND resource.type="cloud_run_revision"
        AND resource.label.service_name="${local.crawler_service}"
        AND metric.label.response_code_class!="2xx"
      EOT

      aggregations {
        alignment_period     = "600s"
        per_series_aligner   = "ALIGN_SUM"
        cross_series_reducer = "REDUCE_SUM"
      }

      comparison      = "COMPARISON_GT"
      threshold_value = 2
      duration        = "0s"

      trigger {
        count = 1
      }
    }
  }

  notification_channels = [
    google_monitoring_notification_channel.email.name,
  ]

  alert_strategy {
    auto_close = "86400s"
  }
}
