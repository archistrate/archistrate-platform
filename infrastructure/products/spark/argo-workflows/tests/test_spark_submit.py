"""Offline tests for spark_submit.py (no cluster): python3 -m unittest discover -s tests"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import spark_submit as ss  # noqa: E402


def history(*states):
    return {str(i): {"currentStateSummary": s, "lastTransitionTime": f"t{i}"}
            for i, s in enumerate(states)}


def status(current, *states):
    return {"currentState": {"currentStateSummary": current},
            "stateTransitionHistory": history(*states)}


class FakeKube:
    """Returns a scripted sequence of SparkApplication statuses."""

    def __init__(self, statuses=(), exists=False, items=()):
        self.statuses = list(statuses)
        self.exists = exists
        self.items = list(items)
        self.calls = []

    def request(self, method, path, body=None, raw=False):
        self.calls.append((method, path, body))
        if method == "POST":
            if self.exists:
                raise ss.KubeError(409, "exists")
            return body
        if method == "DELETE":
            return {}
        if method == "GET" and "labelSelector=spark-role" in path:
            return {"items": []}
        if method == "GET" and "labelSelector" in path:
            return {"items": self.items}
        if method == "GET":
            nxt = self.statuses.pop(0) if self.statuses else None
            if nxt == 404:
                raise ss.KubeError(404, "gone")
            return {"status": nxt}
        raise AssertionError(path)


DEFAULTS = {
    "metadata": {"namespace": "spark", "labels": {"app.kubernetes.io/part-of": "spark-platform"}},
    "spec": {
        "runtimeVersions": {"sparkVersion": "4.0.4"},
        "sparkConf": {"spark.kubernetes.container.image": "img:1", "spark.executor.instances": "1"},
        "applicationTolerations": {"ttlAfterStopMillis": 3600000},
    },
}


class BuildManifestTest(unittest.TestCase):
    def test_python_job_with_params(self):
        m = ss.build_manifest(DEFAULTS, {
            "SPARK_APP_NAME": "My_Job.Run",
            "SPARK_MAIN_APPLICATION_FILE": "local:///opt/job.py",
            "SPARK_ARGUMENTS": '["a", 2]',
            "SPARK_CONF": '{"spark.sql.shuffle.partitions": 8}',
            "SPARK_EXECUTOR_INSTANCES": "3",
            "SPARK_IMAGE": "",
            "WORKFLOW_NAME": "wf-1",
        })
        self.assertEqual(m["metadata"]["name"], "my-job-run")
        self.assertEqual(m["metadata"]["namespace"], "spark")
        self.assertEqual(m["metadata"]["labels"][ss.WORKFLOW_LABEL], "wf-1")
        self.assertEqual(m["metadata"]["labels"]["app.kubernetes.io/part-of"], "spark-platform")
        self.assertEqual(m["spec"]["pyFiles"], "local:///opt/job.py")
        self.assertEqual(m["spec"]["driverArgs"], ["a", "2"])
        conf = m["spec"]["sparkConf"]
        self.assertEqual(conf["spark.executor.instances"], "3")
        self.assertEqual(conf["spark.sql.shuffle.partitions"], "8")
        self.assertEqual(conf["spark.kubernetes.container.image"], "img:1")  # empty SPARK_IMAGE ignored
        self.assertEqual(m["spec"]["runtimeVersions"]["sparkVersion"], "4.0.4")
        self.assertEqual(DEFAULTS["spec"]["sparkConf"]["spark.executor.instances"], "1")  # not mutated

    def test_jvm_job_and_overrides(self):
        m = ss.build_manifest(DEFAULTS, {
            "SPARK_APP_NAME": "pi",
            "SPARK_MAIN_APPLICATION_FILE": "local:///opt/spark/examples/jars/spark-examples.jar",
            "SPARK_MAIN_CLASS": "org.apache.spark.examples.SparkPi",
            "SPARK_SPEC_OVERRIDES": json.dumps({"spec": {"applicationTolerations": {"ttlAfterStopMillis": None,
                                                                                    "resourceRetainPolicy": "Always"}}}),
        })
        self.assertEqual(m["spec"]["jars"], "local:///opt/spark/examples/jars/spark-examples.jar")
        self.assertEqual(m["spec"]["mainClass"], "org.apache.spark.examples.SparkPi")
        tol = m["spec"]["applicationTolerations"]
        self.assertNotIn("ttlAfterStopMillis", tol)
        self.assertEqual(tol["resourceRetainPolicy"], "Always")

    def test_requires_entrypoint_and_valid_json(self):
        with self.assertRaises(SystemExit):
            ss.build_manifest(DEFAULTS, {"SPARK_APP_NAME": "x"})
        with self.assertRaises(SystemExit):
            ss.build_manifest(DEFAULTS, {"SPARK_APP_NAME": "x", "SPARK_MAIN_CLASS": "C",
                                         "SPARK_CONF": "{not json"})

    def test_long_names_are_hashed_and_bounded(self):
        name = ss.sanitize_name("x" * 100)
        self.assertLessEqual(len(name), ss.MAX_NAME)
        self.assertEqual(name, ss.sanitize_name("x" * 100))
        self.assertNotEqual(name, ss.sanitize_name("x" * 101))


class OutcomeTest(unittest.TestCase):
    def test_running_is_not_finished(self):
        self.assertFalse(ss.outcome(status("RunningHealthy", "Submitted", "RunningHealthy"))[0])

    def test_success_after_release(self):
        st = status("ResourceReleased", "Submitted", "RunningHealthy", "Succeeded", "ResourceReleased")
        self.assertEqual(ss.outcome(st)[:3], (True, True, "Succeeded"))

    def test_failure_after_release(self):
        st = status("ResourceReleased", "Submitted", "DriverStartTimedOut", "ResourceReleased")
        self.assertEqual(ss.outcome(st)[:3], (True, False, "DriverStartTimedOut"))

    def test_restart_then_success_uses_last_attempt(self):
        st = status("ResourceReleased", "Submitted", "Failed", "ScheduledToRestart",
                    "RunningHealthy", "Succeeded", "ResourceReleased")
        self.assertTrue(ss.outcome(st)[1])

    def test_history_sorted_numerically(self):
        st = {"currentState": {"currentStateSummary": "ResourceReleased"},
              "stateTransitionHistory": {"10": {"currentStateSummary": "ResourceReleased"},
                                         "9": {"currentStateSummary": "Succeeded"},
                                         "2": {"currentStateSummary": "Failed"}}}
        self.assertTrue(ss.outcome(st)[1])

    def test_retained_resources_final_state(self):
        st = status("TerminatedWithoutReleaseResources", "Submitted", "Failed",
                    "TerminatedWithoutReleaseResources")
        self.assertEqual(ss.outcome(st)[:3], (True, False, "Failed"))


class WaitTest(unittest.TestCase):
    def test_polls_until_released(self):
        kube = FakeKube([
            status("Submitted", "Submitted"),
            status("RunningHealthy", "Submitted", "RunningHealthy"),
            status("ResourceReleased", "Submitted", "RunningHealthy", "Succeeded", "ResourceReleased"),
        ])
        sleeps = []
        self.assertEqual(ss.wait(kube, "spark", "a", 5, 0, sleep=sleeps.append)[:2], (True, "Succeeded"))
        self.assertEqual(sleeps, [5, 5])

    def test_ttl_deleted_after_finish_keeps_outcome(self):
        kube = FakeKube([status("ResourceReleased", "Failed", "ResourceReleased"), 404])
        self.assertEqual(ss.wait(kube, "spark", "a", 1, 0, sleep=lambda s: None)[:2], (False, "Failed"))

    def test_deleted_before_finish_fails(self):
        kube = FakeKube([status("RunningHealthy", "RunningHealthy"), 404])
        self.assertEqual(ss.wait(kube, "spark", "a", 1, 0, sleep=lambda s: None)[1], "Deleted")

    def test_timeout(self):
        ticks = iter(range(0, 1000, 10))
        kube = FakeKube([status("RunningHealthy", "RunningHealthy")] * 10)
        res = ss.wait(kube, "spark", "a", 1, 25, sleep=lambda s: None, clock=lambda: next(ticks))
        self.assertEqual(res[1], "TimedOut")


class SubmitAndCleanupTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.defaults = os.path.join(self.tmp, "defaults.json")
        with open(self.defaults, "w") as f:
            json.dump(DEFAULTS, f)
        self.env = {"SPARK_DEFAULTS_FILE": self.defaults, "OUTPUT_DIR": self.tmp,
                    "SPARK_APP_NAME": "job", "SPARK_MAIN_CLASS": "C", "POLL_SECONDS": "0"}

    def read_output(self, name):
        with open(os.path.join(self.tmp, name)) as f:
            return f.read()

    def test_defaults_from_env_json_win_over_file(self):
        env = dict(self.env, SPARK_DEFAULTS_JSON=json.dumps(
            {"metadata": {"namespace": "team-a"}, "spec": {"sparkConf": {"k": "v"}}}))
        m = ss.build_manifest(ss.load_defaults(env), env)
        self.assertEqual(m["metadata"]["namespace"], "team-a")
        self.assertEqual(m["spec"]["sparkConf"]["k"], "v")

    def test_submit_success_writes_outputs(self):
        kube = FakeKube([status("ResourceReleased", "Succeeded", "ResourceReleased")])
        self.assertEqual(ss.submit(kube, self.env), 0)
        self.assertEqual(self.read_output("app-name"), "job")
        self.assertEqual(self.read_output("final-state"), "Succeeded")
        method, path, body = kube.calls[0]
        self.assertEqual((method, path), ("POST", "/apis/spark.apache.org/v1/namespaces/spark/sparkapplications"))
        self.assertEqual(body["spec"]["mainClass"], "C")

    def test_submit_is_idempotent_on_retry(self):
        kube = FakeKube([status("ResourceReleased", "Failed", "ResourceReleased")], exists=True)
        self.assertEqual(ss.submit(kube, self.env), 1)

    def test_cleanup_deletes_only_running_apps(self):
        kube = FakeKube(items=[
            {"metadata": {"name": "done"},
             "status": status("ResourceReleased", "Succeeded", "ResourceReleased")},
            {"metadata": {"name": "running"}, "status": status("RunningHealthy", "RunningHealthy")},
        ])
        self.assertEqual(ss.cleanup(kube, {"WORKFLOW_NAME": "wf", "SPARK_NAMESPACE": "spark"}), 0)
        deleted = [p for m, p, _ in kube.calls if m == "DELETE"]
        self.assertEqual(deleted, ["/apis/spark.apache.org/v1/namespaces/spark/sparkapplications/running"])


if __name__ == "__main__":
    unittest.main()
