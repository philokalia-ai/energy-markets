"""Independent pieces of work in forked processes, which see all arrays without copying them."""

import multiprocessing

_work = None


def _call(item):
    return _work(item)


def parallel(work, items, workers):
    global _work
    if workers <= 1:
        return [work(i) for i in items]
    _work = work
    with multiprocessing.get_context("fork").Pool(workers) as pool:
        return pool.map(_call, items, chunksize=1)
