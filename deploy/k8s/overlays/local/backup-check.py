"""Reports when the newest base backup in Garage finished (OT-014 5.3).

Run by the backup-check CronJob in the barman-cloud plugin's sidecar image,
whose Barman reads the backups the plugin restores from. Sends one gauge,
backup.last_success_timestamp (Unix seconds; 0 with no finished backup), to the
collector over OTLP/HTTP JSON; BackupNotSucceeding alerts on it
(deploy/observability/alerts/cluster/backups.yml). Exits non-zero when it can't
read Garage or reach the collector, sending nothing: the last value stays and
the alert fires once that backup is old.
"""

import json
import os
import sys
import time
import urllib.request

from barman.cloud import CloudBackupCatalog
from barman.cloud_providers.aws_s3 import S3CloudInterface

server = os.environ["BACKUP_SERVER"]
catalog = CloudBackupCatalog(
    S3CloudInterface(
        url=os.environ["BACKUP_DESTINATION"],
        endpoint_url=os.environ["S3_ENDPOINT"],
        addressing_style="path",
    ),
    server,
)
newest = max(
    (
        b.end_time.timestamp()
        for b in catalog.get_backup_list().values()
        if b.status == "DONE" and b.end_time
    ),
    default=0.0,
)


def attrs(**kv):
    return [{"key": k, "value": {"stringValue": v}} for k, v in kv.items()]


body = {
    "resourceMetrics": [
        {
            "resource": {
                "attributes": attrs(
                    **{
                        "service.name": "backup-check",
                        "deployment.environment.name": os.environ["DEPLOYMENT_ENVIRONMENT"],
                    }
                )
            },
            "scopeMetrics": [
                {
                    "scope": {"name": "backup-check"},
                    "metrics": [
                        {
                            "name": "backup.last_success_timestamp",
                            "unit": "s",
                            "description": "End of the newest finished base backup in object storage",
                            "gauge": {
                                "dataPoints": [
                                    {
                                        "asDouble": newest,
                                        "timeUnixNano": str(time.time_ns()),
                                        "attributes": attrs(server=server),
                                    }
                                ]
                            },
                        }
                    ],
                }
            ],
        }
    ]
}
request = urllib.request.Request(
    os.environ["OTLP_METRICS_ENDPOINT"],
    data=json.dumps(body).encode(),
    headers={"Content-Type": "application/json"},
)
with urllib.request.urlopen(request, timeout=30) as response:
    answer = response.read()
# A 200 can still reject points: OTLP reports them in partialSuccess.
rejected = int((json.loads(answer or b"{}").get("partialSuccess") or {}).get("rejectedDataPoints") or 0)
if rejected:
    sys.exit(f"the collector rejected {rejected} data points: {answer.decode(errors='replace')}")
print(f"newest finished backup of {server}: {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(newest))}")
