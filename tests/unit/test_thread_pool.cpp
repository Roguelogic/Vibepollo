/**
 * @file tests/unit/test_thread_pool.cpp
 * @brief Unit tests for ThreadPool priority elevation, input-worker isolation from
 *        background housekeeping, fire-and-forget post(), and timer teardown.
 */

#include "src/thread_pool.h"

#include <atomic>
#include <chrono>
#include <future>
#include <gtest/gtest.h>
#include <mutex>
#include <string>

#ifdef __APPLE__
  #include <pthread.h>
  #include <sys/qos.h>
#endif

namespace platf {
  namespace {
    std::mutex g_test_thread_state_mutex;
    std::string g_last_thread_name;
    std::optional<thread_priority_e> g_last_priority;
  }  // namespace

  void set_thread_name(std::string_view name) {
    {
      std::lock_guard lg {g_test_thread_state_mutex};
      g_last_thread_name = std::string {name};
    }
#ifdef __APPLE__
    std::string thread_name {name};
    pthread_setname_np(thread_name.c_str());
#endif
  }

  void adjust_thread_priority(thread_priority_e priority) {
    {
      std::lock_guard lg {g_test_thread_state_mutex};
      g_last_priority = priority;
    }
#ifdef __APPLE__
    qos_class_t mac_priority = QOS_CLASS_DEFAULT;
    switch (priority) {
      case thread_priority_e::low:
        mac_priority = QOS_CLASS_UTILITY;
        break;
      case thread_priority_e::normal:
        mac_priority = QOS_CLASS_DEFAULT;
        break;
      case thread_priority_e::high:
        mac_priority = QOS_CLASS_USER_INITIATED;
        break;
      case thread_priority_e::critical:
        mac_priority = QOS_CLASS_USER_INTERACTIVE;
        break;
    }
    pthread_set_qos_class_self_np(mac_priority, 0);
#endif
  }
}  // namespace platf

TEST(ThreadPoolTests, DedicatedInputWorkerElevatesToUserInteractiveAndIsIsolatedFromBlockedHousekeepingPool) {
  using namespace std::chrono_literals;

  thread_pool_util::ThreadPool housekeeping_pool;
  thread_pool_util::ThreadPool input_pool;

  housekeeping_pool.start(1, "TaskPool::worker");
  input_pool.start(1, "Input::worker", platf::thread_priority_e::critical);

  // Verify the input worker runs on a distinct thread with critical / USER_INTERACTIVE QoS.
  std::promise<std::thread::id> input_tid_promise;
  auto input_tid_future = input_tid_promise.get_future();
#ifdef __APPLE__
  std::atomic<qos_class_t> observed_qos {QOS_CLASS_UNSPECIFIED};
#endif
  input_pool.post([&]() {
#ifdef __APPLE__
    qos_class_t qos = QOS_CLASS_UNSPECIFIED;
    int rel_prio = 0;
    if (pthread_get_qos_class_np(pthread_self(), &qos, &rel_prio) == 0) {
      observed_qos.store(qos, std::memory_order_release);
    }
#endif
    input_tid_promise.set_value(std::this_thread::get_id());
  });

  ASSERT_EQ(input_tid_future.wait_for(2s), std::future_status::ready);
  const auto input_tid = input_tid_future.get();
  EXPECT_NE(input_tid, std::this_thread::get_id());
#ifdef __APPLE__
  EXPECT_EQ(observed_qos.load(std::memory_order_acquire), QOS_CLASS_USER_INTERACTIVE);
#endif

  // Block housekeeping_pool (simulating a slow 60s update::periodic() call) and verify
  // input_pool continues dispatching events immediately with zero stall.
  std::promise<void> housekeeping_blocked;
  auto housekeeping_blocked_future = housekeeping_blocked.get_future();
  std::promise<void> release_housekeeping;
  auto release_housekeeping_future = release_housekeeping.get_future().share();
  std::thread::id housekeeping_tid {};

  housekeeping_pool.post([&]() {
    housekeeping_tid = std::this_thread::get_id();
    housekeeping_blocked.set_value();
    release_housekeeping_future.wait();
  });
  ASSERT_EQ(housekeeping_blocked_future.wait_for(2s), std::future_status::ready);
  EXPECT_NE(housekeeping_tid, input_tid);

  std::promise<int> input_done;
  auto input_done_future = input_done.get_future();
  const auto started = std::chrono::steady_clock::now();
  input_pool.post([&]() {
    input_done.set_value(123);
  });

  ASSERT_EQ(input_done_future.wait_for(500ms), std::future_status::ready);
  EXPECT_EQ(input_done_future.get(), 123);
  EXPECT_LT(std::chrono::steady_clock::now() - started, 250ms);

  // Pending delayed timers are released cleanly by clear_timers() before shutdown.
  auto timer_sentinel = std::make_shared<int>(77);
  std::weak_ptr<int> weak_sentinel = timer_sentinel;
  input_pool.pushDelayed([captured = std::move(timer_sentinel)]() {
    (void) captured;
  }, 60s);
  EXPECT_FALSE(weak_sentinel.expired());
  input_pool.clear_timers();
  EXPECT_TRUE(weak_sentinel.expired());

  // Simulate shutdown where a worker task schedules a new future timer right before
  // stop()/join(), and releasing that timer post-join posts a cleanup task (like ~gamepad_t()).
  struct destructor_poster_t {
    thread_pool_util::ThreadPool *pool;
    std::atomic<int> *cleanup_ran;
    destructor_poster_t(thread_pool_util::ThreadPool *p, std::atomic<int> *ran):
        pool {p},
        cleanup_ran {ran} {
    }
    destructor_poster_t(const destructor_poster_t &) = delete;
    destructor_poster_t &operator=(const destructor_poster_t &) = delete;
    ~destructor_poster_t() {
      pool->post([ran = cleanup_ran]() {
        ran->fetch_add(1, std::memory_order_release);
      });
    }
  };
  std::atomic<int> cleanup_ran {0};
  auto late_timer_owner = std::make_shared<destructor_poster_t>(&input_pool, &cleanup_ran);
  std::weak_ptr<destructor_poster_t> weak_late_timer = late_timer_owner;

  std::promise<void> worker_scheduled_timer;
  auto worker_scheduled_future = worker_scheduled_timer.get_future();
  input_pool.post([&input_pool, owner = std::move(late_timer_owner), &worker_scheduled_timer]() mutable {
    input_pool.pushDelayed([captured = std::move(owner)]() {
      (void) captured;
    }, 60s);
    worker_scheduled_timer.set_value();
  });
  ASSERT_EQ(worker_scheduled_future.wait_for(2s), std::future_status::ready);
  EXPECT_FALSE(weak_late_timer.expired());

  release_housekeeping.set_value();
  input_pool.stop();
  input_pool.join();
  // Post-join clear_timers() + synchronous drain releases the surviving timer and
  // executes the cleanup task posted by its destructor before resources tear down.
  input_pool.clear_timers();
  EXPECT_TRUE(weak_late_timer.expired());
  while (auto task = input_pool.pop()) {
    (*task)->run();
  }
  EXPECT_EQ(cleanup_ran.load(std::memory_order_acquire), 1);

  // Idempotent join after stop must stay safe.
  input_pool.join();

  housekeeping_pool.stop();
  housekeeping_pool.join();
}
