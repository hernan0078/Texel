// Host check for compare-vu-packet-queue-signal.diff.
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <semaphore>
#include <thread>

#include "common/boost_spsc_queue.hpp"

struct Packet
{
    std::uint64_t sequence, payload;
};

static void require(bool condition, const char* reason)
{
    if (!condition)
    {
        std::fprintf(stderr, "%s\n", reason);
        std::abort();
    }
}

template <size_t Capacity>
static void check()
{
    ringbuffer_base<Packet, Capacity, true> queue;
    constexpr std::uint64_t salt = 0x59d842ffce933143ULL;
    constexpr std::uint64_t packets = 20000;
    for (unsigned schedule = 0; schedule < 3; ++schedule)
    {
        std::binary_semaphore start(0), published(0);
        unsigned posts = 0, waits = 0;
        std::thread producer([&] {
            start.acquire();
            for (std::uint64_t i = 0; i < packets; ++i)
            {
                if (schedule == 1 && i % 7 == 0)
                    std::this_thread::yield();
                bool wake = false;
                while (!queue.push({i, i ^ salt}, &wake))
                    std::this_thread::yield();
                if (wake)
                {
                    ++posts;
                    published.release();
                }
            }
        });
        for (std::uint64_t expected = 0; expected < packets; ++expected)
        {
            if (!queue.reader_has_item())
            {
                if (schedule == 0)
                    std::this_thread::yield();
                const bool armed = queue.request_reader_signal();
                if (expected == 0)
                {
                    require(armed, "empty queue did not accept the first reservation");
                    start.release();
                }
                if (armed)
                {
                    ++waits;
                    require(published.try_acquire_for(std::chrono::seconds(5)), "producer missed a wake");
                }
            }
            require(queue.reader_has_item(), "consumer woke without a packet");
            const Packet item = queue.front();
            require(item.sequence == expected && item.payload == (expected ^ salt), "packet mismatch");
            if (schedule == 2 && expected % 5 == 0)
                std::this_thread::yield();
            queue.pop();
        }
        producer.join();
        require(posts == waits && !published.try_acquire(), "unmatched packet notification");
        require(!queue.reader_has_item() && queue.size() == 0, "queued data after the last packet");
        queue.reset();
    }
}

int main()
{
    check<2>();
    check<3>();
    check<7>();
    check<64>();
    std::puts("240000 ordered packets across four capacities and three schedules");
}
