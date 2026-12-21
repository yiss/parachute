"""Exercise d1 submission order without MLX, model weights, network calls or timing assumptions."""
import itertools
import queue
import threading
import unittest
from types import SimpleNamespace

from server import Engine


class QueueTests(unittest.TestCase):
    def test_speech_precedes_pending_images_and_preserves_fifo(self):
        engine = Engine.__new__(Engine)
        engine.jobs = queue.PriorityQueue()
        engine.sequence = itertools.count()
        engine.model = SimpleNamespace(system_one=lambda state, questions, media: {'id': state})
        # Block the worker until all four jobs have entered the queue. Use one submitter per
        # request, as the HTTP server does, with an explicit barrier after each insertion.
        submitted = threading.Event()
        put = engine.jobs.put

        def enqueue(job):
            put(job)
            submitted.set()

        engine.jobs.put = enqueue
        threads = []
        for name in ['screen1', 'voice1', 'screen2', 'voice2']:
            voice = name.startswith('voice')
            args = (name, {'command_complete' if voice else 'loading': {}}, [] if voice else [1], [])
            submitted.clear()
            thread = threading.Thread(target=engine.run, args=args, daemon=True)
            thread.start()
            self.assertTrue(submitted.wait(2))
            threads.append(thread)
        order = []
        for _ in threads:
            _, _, future, job = engine.jobs.get_nowait()
            result = job()
            order.append(result['id'])
            future.set_result(result)
        for thread in threads:
            thread.join(2)
            self.assertFalse(thread.is_alive())
        self.assertEqual(order, ['voice1', 'voice2', 'screen1', 'screen2'])


if __name__ == '__main__':
    unittest.main()
