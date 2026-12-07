"""Local concurrency correctness check; this is not a throughput benchmark."""
import argparse
import collections
import concurrent.futures
import json
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8080"


def inventory():
    with urllib.request.urlopen(BASE + "/tickets", timeout=30) as response:
        return json.load(response)


def book(_):
    req = urllib.request.Request(BASE + "/bookings", data=b"", method="POST")
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            return response.status, json.load(response)["booking_id"]
    except urllib.error.HTTPError as error:
        return error.code, None
    except (OSError, ValueError, KeyError) as error:
        return str(error), None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--requests", type=int, default=1020)
    parser.add_argument("--workers", type=int, default=32)
    args = parser.parse_args()
    before = inventory()
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as executor:
        results = list(executor.map(book, range(args.requests)))
    after = inventory()
    counts = collections.Counter(status for status, _ in results)
    ids = [booking_id for status, booking_id in results if status == 201]
    print("Before:", before)
    print("HTTP results:", dict(counts))
    print("After:", after)
    expected = min(before["available"], args.requests)
    assert counts[201] == expected, "unexpected number of successful bookings"
    assert counts[409] == args.requests - expected, "unexpected failures"
    assert len(set(ids)) == len(ids), "duplicate booking ID"
    assert after["available"] == before["available"] - expected
    assert after["booked"] == before["booked"] + expected
    assert after["available"] >= 0
    assert after["available"] + after["booked"] == after["capacity"]
    print("PASS: no overselling detected in this run.")


if __name__ == "__main__":
    main()
