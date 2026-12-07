from results_auth import configure_results_auth
from locust import HttpUser, task
from urllib3.exceptions import InsecureRequestWarning
import urllib3

urllib3.disable_warnings(InsecureRequestWarning)


class FetchRecordsTest(HttpUser):
    '''
    User scenario to fetch a specific record
    '''
    def on_start(self):
        self.client.verify = False
        configure_results_auth(self.client)

        response = self.client.get(
            "/apis/results.tekton.dev/v1alpha2/parents/-/results/-/records",
            name="fetch_id",
            timeout=(10, 30),
        )
        response.raise_for_status()
        for record in response.json().get("records") or []:
            data = record.get("data") or {}
            if record.get("name") and str(data.get("type", "")).endswith(".TaskRun"):
                self.record_id = record["name"]
                return
        raise RuntimeError("No TaskRun record available for GetRecord")

    @task
    def get_record(self) -> None:
        """Get Record for a particular result"""
        self.client.get(
            f"/apis/results.tekton.dev/v1alpha2/parents/{self.record_id}",
            name="/record",
            timeout=(10, 30),
        )
