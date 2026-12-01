/**
 * @file tests/unit/test_thread_safe.cpp
 * @brief Test src/thread_safe.h
 */

#include "src/thread_safe.h"
#include "src/video_packet_queue.h"

#include <atomic>
#include <future>
#include <gtest/gtest.h>
#include <thread>

namespace {
  // A producer paused while constructing its payload models a descheduled
  // thread holding the queue/event mutex. Status polls must not wait for it.
  struct paused_payload_t {
    paused_payload_t() = default;

    paused_payload_t(std::promise<void> &entered, std::shared_future<void> resume) {
      entered.set_value();
      resume.wait();
    }
  };

  template<class Mailbox>
  void check_empty_polls_during_publish() {
    using namespace std::chrono_literals;
    Mailbox mailbox;
    std::promise<void> entered;
    auto entered_future = entered.get_future();
    std::promise<void> resume;
    auto resume_future = resume.get_future().share();
    std::thread producer {[&] {
      mailbox.raise(entered, resume_future);
    }};
    const auto producer_status = entered_future.wait_for(2s);
    auto observer = std::async(std::launch::async, [&] {
      const bool running = mailbox.running();
      const bool ready = mailbox.peek();
      const bool popped = static_cast<bool>(mailbox.pop(0ms));
      return running && !ready && !popped;
    });
    const auto observer_status = observer.wait_for(1s);
    // Always release and join, including when the regression blocks the poll.
    resume.set_value();
    producer.join();
    EXPECT_EQ(producer_status, std::future_status::ready);
    EXPECT_EQ(observer_status, std::future_status::ready);
    if (observer_status == std::future_status::ready) {
      EXPECT_TRUE(observer.get());
      EXPECT_TRUE(mailbox.peek());
      EXPECT_TRUE(mailbox.pop(0ms));
      EXPECT_FALSE(mailbox.peek());
    }
  }

  template<class Mailbox>
  void check_ready_polls_during_publish() {
    using namespace std::chrono_literals;
    Mailbox mailbox;
    mailbox.raise();
    std::promise<void> entered;
    auto entered_future = entered.get_future();
    std::promise<void> resume;
    auto resume_future = resume.get_future().share();
    std::thread producer {[&] {
      mailbox.raise(entered, resume_future);
    }};
    const auto producer_status = entered_future.wait_for(2s);
    auto observer = std::async(std::launch::async, [&] {
      return mailbox.peek() && !mailbox.pop(0ms);
    });
    const auto observer_status = observer.wait_for(1s);
    // Always release and join, including when the regression blocks the poll.
    resume.set_value();
    producer.join();
    EXPECT_EQ(producer_status, std::future_status::ready);
    EXPECT_EQ(observer_status, std::future_status::ready);
    if (observer_status == std::future_status::ready) {
      EXPECT_TRUE(observer.get());
    }
  }
}  // namespace

TEST(ThreadSafeSharedTests, TryRefDoesNotConstructAnIdleObject) {
  int constructions = 0;
  int destructions = 0;
  auto shared = safe::make_shared<int>(
    [&](int &value) {
      ++constructions;
      value = 42;
      return 0;
    },
    [&](int &) {
      ++destructions;
    }
  );

  {
    auto idle = shared.try_ref();
    EXPECT_FALSE(idle);
  }
  EXPECT_EQ(constructions, 0);
  EXPECT_EQ(destructions, 0);

  {
    auto active = shared.ref();
    ASSERT_TRUE(active);
    EXPECT_EQ(*active.get(), 42);

    auto alias = shared.try_ref();
    ASSERT_TRUE(alias);
    EXPECT_EQ(constructions, 1);
    EXPECT_EQ(destructions, 0);
  }

  EXPECT_EQ(constructions, 1);
  EXPECT_EQ(destructions, 1);
  EXPECT_FALSE(shared.try_ref());
}

TEST(ThreadSafeSharedTests, TryRefKeepsTheObjectAliveAfterTheOriginalReferenceIsReleased) {
  int destructions = 0;
  auto shared = safe::make_shared<int>(
    [](int &value) {
      value = 42;
      return 0;
    },
    [&](int &) {
      ++destructions;
    }
  );

  auto original = shared.ref();
  auto alias = shared.try_ref();
  ASSERT_TRUE(alias);
  original.release();
  EXPECT_EQ(destructions, 0);
  EXPECT_EQ(*alias.get(), 42);

  auto last = shared.try_ref();
  ASSERT_TRUE(last);
  alias.release();
  EXPECT_EQ(destructions, 0);
  last.release();
  EXPECT_EQ(destructions, 1);
  EXPECT_FALSE(shared.try_ref());
}

TEST(ThreadSafeQueueTests, EmptyCapturePollsDoNotWaitForPayloadConstruction) {
  check_empty_polls_during_publish<safe::queue_t<paused_payload_t>>();
}

TEST(ThreadSafeEventTests, EmptyCapturePollsDoNotWaitForPayloadConstruction) {
  check_empty_polls_during_publish<safe::event_t<paused_payload_t>>();
}

TEST(ThreadSafeQueueTests, ReadyCapturePollsDoNotWaitForPayloadConstruction) {
  check_ready_polls_during_publish<safe::queue_t<paused_payload_t>>();
}

TEST(ThreadSafeEventTests, ReadyCapturePollsDoNotWaitForPayloadConstruction) {
  check_ready_polls_during_publish<safe::event_t<paused_payload_t>>();
}

TEST(ThreadSafeEventTests, UnchangedGenerationDoesNotWaitForPayloadConstruction) {
  using namespace std::chrono_literals;
  safe::event_t<paused_payload_t> event;
  auto generation = event.generation();
  std::promise<void> entered;
  auto entered_future = entered.get_future();
  std::promise<void> resume;
  auto resume_future = resume.get_future().share();
  std::thread producer {[&] {
    event.raise(entered, resume_future);
  }};
  const auto producer_status = entered_future.wait_for(2s);
  auto observer = std::async(std::launch::async, [&] {
    return !event.view_if_newer(generation);
  });
  const auto observer_status = observer.wait_for(1s);
  resume.set_value();
  producer.join();
  EXPECT_EQ(producer_status, std::future_status::ready);
  EXPECT_EQ(observer_status, std::future_status::ready);
  if (observer_status == std::future_status::ready) {
    EXPECT_TRUE(observer.get());
    EXPECT_TRUE(event.view_if_newer(generation));
    EXPECT_FALSE(event.view_if_newer(generation));
  }
}

TEST(ThreadSafeEventTests, LateOlderSnapshotCannotReplaceNewerPublishedVersion) {
  using namespace std::chrono_literals;
  struct snapshot_t {
    std::uint64_t generation;
    std::uint64_t sequence;
  };
  const auto is_older = [](const snapshot_t &candidate, const snapshot_t &current) {
    return candidate.generation < current.generation ||
           (candidate.generation == current.generation && candidate.sequence < current.sequence);
  };

  safe::event_t<snapshot_t> event;
  std::promise<void> older_snapshot_ready;
  auto older_snapshot_ready_future = older_snapshot_ready.get_future();
  std::promise<void> allow_older_raise;
  auto allow_older_raise_future = allow_older_raise.get_future().share();
  std::atomic_bool older_accepted {true};
  std::thread older_publisher {[&] {
    const snapshot_t stale {9, 11};
    older_snapshot_ready.set_value();
    allow_older_raise_future.wait();
    older_accepted.store(event.raise_monotonic(stale, is_older), std::memory_order_release);
  }};

  const auto older_ready = older_snapshot_ready_future.wait_for(2s) == std::future_status::ready;
  if (older_ready) {
    EXPECT_TRUE(event.raise_monotonic(snapshot_t {9, 12}, is_older));
    const auto latest_before = event.view(0ms);
    EXPECT_TRUE(latest_before);
    if (latest_before) {
      EXPECT_EQ(latest_before->sequence, 12);
    }
  }
  allow_older_raise.set_value();
  older_publisher.join();

  ASSERT_TRUE(older_ready);
  EXPECT_FALSE(older_accepted.load(std::memory_order_acquire));
  const auto latest = event.view(0ms);
  ASSERT_TRUE(latest);
  EXPECT_EQ(latest->generation, 9);
  EXPECT_EQ(latest->sequence, 12);
}

TEST(ThreadSafeEventTests, SubscribeNotifiesOnAcceptedRaisesAndPrunesRetiredListeners) {
  struct snapshot_t {
    std::uint64_t generation;
    std::uint64_t sequence;
  };
  const auto is_older = [](const snapshot_t &candidate, const snapshot_t &current) {
    return candidate.generation < current.generation ||
           (candidate.generation == current.generation && candidate.sequence < current.sequence);
  };

  safe::event_t<snapshot_t> event;
  int persistent_notifications = 0;
  int one_shot_notifications = 0;
  std::uint64_t observed_generation = 0;

  event.subscribe([&]() -> bool {
    ++persistent_notifications;
    const auto latest = event.view_if_newer(observed_generation);
    EXPECT_TRUE(latest);
    return true;
  });
  event.subscribe([&]() -> bool {
    ++one_shot_notifications;
    return false;
  });

  EXPECT_TRUE(event.raise_monotonic(snapshot_t {1, 1}, is_older));
  EXPECT_EQ(persistent_notifications, 1);
  EXPECT_EQ(one_shot_notifications, 1);

  // Stale monotonic raises must NOT wake subscribers.
  EXPECT_FALSE(event.raise_monotonic(snapshot_t {1, 0}, is_older));
  EXPECT_EQ(persistent_notifications, 1);
  EXPECT_EQ(one_shot_notifications, 1);

  // Accepted updates wake active subscribers while retired ones remain pruned.
  EXPECT_TRUE(event.raise_monotonic(snapshot_t {1, 2}, is_older));
  EXPECT_EQ(persistent_notifications, 2);
  EXPECT_EQ(one_shot_notifications, 1);

  event.raise(snapshot_t {2, 0});
  EXPECT_EQ(persistent_notifications, 3);
  EXPECT_EQ(one_shot_notifications, 1);

  event.stop();
  event.raise(snapshot_t {3, 0});
  EXPECT_EQ(persistent_notifications, 3);
}

TEST(MailRegistryTests, QueueLookupReplacesExpiredPost) {
  constexpr auto id = "stale_queue";
  auto mail = std::make_shared<safe::mail_raw_t>();
  auto original = mail->queue<int>(id);
  std::weak_ptr<void> stale = original;

  original.reset();
  ASSERT_TRUE(stale.expired());
  mail->id_to_post.emplace(id, stale);

  auto replacement = mail->queue<int>(id);

  ASSERT_NE(replacement, nullptr);
  EXPECT_FALSE(std::weak_ptr<void> {replacement}.expired());
}

TEST(MailRegistryTests, EventLookupReplacesExpiredPost) {
  constexpr auto id = "stale_event";
  auto mail = std::make_shared<safe::mail_raw_t>();
  auto original = mail->event<bool>(id);
  std::weak_ptr<void> stale = original;

  original.reset();
  ASSERT_TRUE(stale.expired());
  mail->id_to_post.emplace(id, stale);

  auto replacement = mail->event<bool>(id);

  ASSERT_NE(replacement, nullptr);
  EXPECT_FALSE(std::weak_ptr<void> {replacement}.expired());
}

TEST(ThreadSafeQueueTests, PeekAndRunningTrackPublishedQueueState) {
  using namespace std::chrono_literals;

  safe::queue_t<int> queue;
  EXPECT_TRUE(queue.running());
  EXPECT_FALSE(queue.peek());

  queue.raise(7);
  EXPECT_TRUE(queue.peek());
  ASSERT_EQ(queue.pop(0ms), 7);
  EXPECT_FALSE(queue.peek());

  queue.stop();
  EXPECT_FALSE(queue.running());
  EXPECT_FALSE(queue.pop(0ms));
}

TEST(ThreadSafeQueueTests, LatestSnapshotsPreserveOtherSessionsAndQueuePosition) {
  using namespace std::chrono_literals;
  using snapshot_t = std::pair<int, int>;
  safe::queue_t<std::unique_ptr<snapshot_t>> queue(3);
  auto publish = [&](int session, int frame) {
    return queue.raise_latest(std::make_unique<snapshot_t>(session, frame), [session](const auto &pending) {
      return pending->first == session;
    });
  };
  ASSERT_TRUE(publish(1, 1));
  ASSERT_TRUE(publish(2, 10));
  ASSERT_TRUE(publish(3, 20));
  for (int frame = 2; frame <= 100; ++frame) {
    ASSERT_TRUE(publish(1, frame));
  }
  EXPECT_FALSE(publish(4, 30));  // a full queue must not discard other sessions
  auto first = queue.pop(0ms);
  ASSERT_TRUE(first);
  EXPECT_EQ(*first, snapshot_t(1, 100));
  auto second = queue.pop(0ms);
  ASSERT_TRUE(second);
  EXPECT_EQ(*second, snapshot_t(2, 10));
  auto third = queue.pop(0ms);
  ASSERT_TRUE(third);
  EXPECT_EQ(*third, snapshot_t(3, 20));
  EXPECT_FALSE(queue.peek());
  EXPECT_FALSE(queue.pop(0ms));
  queue.stop();
  EXPECT_FALSE(publish(1, 101));
}

TEST(ThreadSafeQueueTests, NonpositivePollsPreserveQueueStateAndConsumeReadyValues) {
  using namespace std::chrono_literals;

  safe::queue_t<int> queue;
  EXPECT_FALSE(queue.pop(0ms));
  EXPECT_FALSE(queue.pop(-1ms));
  EXPECT_TRUE(queue.running());

  queue.raise(7);
  queue.raise(9);
  EXPECT_EQ(queue.pop(-1ms), 7);
  EXPECT_EQ(queue.pop(0ms), 9);
  EXPECT_FALSE(queue.pop(0ms));
}

TEST(ThreadSafeQueueTests, DrainConsumesEveryQueuedValueAndClearsReadiness) {
  using namespace std::chrono_literals;
  safe::queue_t<int> queue {4};
  ASSERT_TRUE(queue.try_raise(7));
  ASSERT_TRUE(queue.try_raise(9));

  const auto values = queue.drain();
  EXPECT_EQ(values, (std::vector<int> {7, 9}));
  EXPECT_FALSE(queue.peek());
  EXPECT_TRUE(queue.running());
  EXPECT_FALSE(queue.pop(0ms));

  queue.stop();
  EXPECT_TRUE(queue.drain().empty());
}

TEST(ThreadSafeQueueTests, PositiveTimeoutWaitsForProducer) {
  using namespace std::chrono_literals;

  safe::queue_t<int> queue;
  std::thread producer {[&] {
    std::this_thread::sleep_for(10ms);
    queue.raise(9);
  }};

  EXPECT_EQ(queue.pop(1s), 9);
  producer.join();
  EXPECT_FALSE(queue.pop(1ms));
}

TEST(ThreadSafeQueueTests, WaitForDataDoesNotConsumeTheQueuedValue) {
  using namespace std::chrono_literals;

  safe::queue_t<int> queue;
  std::thread producer {[&] {
    std::this_thread::sleep_for(1ms);
    queue.raise(9);
  }};

  EXPECT_TRUE(queue.wait_for_data(100ms));
  ASSERT_EQ(queue.pop(0ms), 9);
  EXPECT_FALSE(queue.wait_for_data(0ms));
  producer.join();
}

TEST(ThreadSafeQueueTests, TryRaiseRejectsOverflowWithoutDiscardingQueuedValues) {
  using namespace std::chrono_literals;

  safe::queue_t<int> queue {2};
  EXPECT_TRUE(queue.try_raise(1));
  EXPECT_TRUE(queue.try_raise(2));
  EXPECT_FALSE(queue.try_raise(3));

  EXPECT_EQ(queue.pop(0ms), 1);
  EXPECT_EQ(queue.pop(0ms), 2);
  EXPECT_FALSE(queue.pop(0ms));

  queue.stop();
  EXPECT_FALSE(queue.try_raise(4));
}

TEST(ThreadSafeQueueTests, DiscardMatchingProducerPreservesOtherQueueItemsAndReadiness) {
  using namespace std::chrono_literals;
  using message_t = std::pair<int, int>;
  safe::queue_t<message_t> queue {4};
  queue.try_raise(1, 10);
  queue.try_raise(2, 20);
  queue.try_raise(1, 11);
  queue.try_raise(3, 30);

  queue.discard_if([](const message_t &message) { return message.first == 1; });
  EXPECT_TRUE(queue.peek());
  ASSERT_TRUE(queue.try_raise(2, 21));
  const auto second = queue.pop(0ms);
  ASSERT_TRUE(second);
  EXPECT_EQ(*second, message_t(2, 20));
  const auto third = queue.pop(0ms);
  ASSERT_TRUE(third);
  EXPECT_EQ(*third, message_t(3, 30));

  queue.discard_if([](const message_t &) { return true; });
  EXPECT_FALSE(queue.peek());
  EXPECT_TRUE(queue.running());
  EXPECT_FALSE(queue.pop(0ms));
  queue.stop();
  queue.discard_if([](const message_t &) { return true; });
  EXPECT_FALSE(queue.running());
  EXPECT_FALSE(queue.try_raise(1, 12));
}

TEST(ThreadSafeEventTests, PeekAndRunningTrackPublishedEventState) {
  safe::event_t<int> event;
  EXPECT_TRUE(event.running());
  EXPECT_FALSE(event.peek());

  event.raise(7);
  EXPECT_TRUE(event.peek());
  ASSERT_EQ(event.pop(), 7);
  EXPECT_FALSE(event.peek());

  event.stop();
  EXPECT_FALSE(event.running());
  EXPECT_FALSE(event.peek());
}

TEST(ThreadSafeEventTests, ConcurrentRaiseAndStopRemainConsistent) {
  safe::event_t<int> event;
  std::atomic<bool> start {false};

  std::thread producer {[&] {
    while (!start.load(std::memory_order_acquire)) {
      std::this_thread::yield();
    }
    for (int value = 0; value < 1000; ++value) {
      event.raise(value);
    }
  }};
  std::thread observer {[&] {
    start.store(true, std::memory_order_release);
    while (event.running()) {
      static_cast<void>(event.peek());
    }
  }};

  producer.join();
  event.stop();
  observer.join();

  EXPECT_FALSE(event.running());
  EXPECT_FALSE(event.peek());
}

TEST(ThreadSafeEventTests, NonblockingDrainCannotWaitAfterAnotherConsumerWins) {
  using namespace std::chrono_literals;

  safe::event_t<int> event;
  event.raise(7);
  ASSERT_TRUE(event.peek());

  std::thread consumer {[&] {
    EXPECT_EQ(event.pop(), 7);
  }};
  consumer.join();

  const auto drain_started = std::chrono::steady_clock::now();
  EXPECT_FALSE(event.pop(0ms));
  EXPECT_LT(std::chrono::steady_clock::now() - drain_started, 50ms);
}

TEST(ThreadSafeEventTests, GenerationViewsBroadcastOncePerObserver) {
  safe::event_t<int> event;
  std::uint64_t first_observer {};
  std::uint64_t second_observer {};

  event.raise(7);
  EXPECT_EQ(event.view_if_newer(first_observer), 7);
  EXPECT_EQ(event.view_if_newer(second_observer), 7);
  EXPECT_FALSE(event.view_if_newer(first_observer));
  EXPECT_FALSE(event.view_if_newer(second_observer));

  event.raise(9);
  EXPECT_EQ(event.view_if_newer(first_observer), 9);
  EXPECT_EQ(event.view_if_newer(second_observer), 9);
}

TEST(ThreadSafeEventTests, ObserverCanBaselinePastAStickyHistoricalValue) {
  safe::event_t<int> event;
  event.raise(7);

  auto observed_generation = event.generation();
  EXPECT_FALSE(event.view_if_newer(observed_generation));

  event.raise(9);
  EXPECT_EQ(event.view_if_newer(observed_generation), 9);
}

TEST(ThreadSafeEventTests, ConcurrentGenerationObserversBothReceiveTheBroadcast) {
  safe::event_t<int> event;
  std::uint64_t first_generation {};
  std::uint64_t second_generation {};
  std::optional<int> first_value;
  std::optional<int> second_value;
  std::atomic<bool> start {false};

  event.raise(11);
  std::thread first {[&] {
    while (!start.load(std::memory_order_acquire)) {
      std::this_thread::yield();
    }
    first_value = event.view_if_newer(first_generation);
  }};
  std::thread second {[&] {
    while (!start.load(std::memory_order_acquire)) {
      std::this_thread::yield();
    }
    second_value = event.view_if_newer(second_generation);
  }};

  start.store(true, std::memory_order_release);
  first.join();
  second.join();

  EXPECT_EQ(first_value, 11);
  EXPECT_EQ(second_value, 11);
  EXPECT_EQ(first_generation, event.generation());
  EXPECT_EQ(second_generation, event.generation());
}

TEST(ThreadSafeQueueTests, StopAndResetHideBufferedValuesAndAllowReuse) {
  using namespace std::chrono_literals;
  safe::queue_t<int> queue;
  queue.raise(1);
  queue.stop();
  EXPECT_FALSE(queue.running());
  EXPECT_FALSE(queue.peek());
  EXPECT_FALSE(queue.pop(0ms));
  EXPECT_FALSE(queue.wait_for_data(0ms));
  EXPECT_FALSE(queue.try_raise(2));
  queue.raise(3);
  queue.reset();
  EXPECT_TRUE(queue.running());
  EXPECT_FALSE(queue.peek());
  EXPECT_FALSE(queue.pop(0ms));
  queue.raise(4);
  EXPECT_EQ(queue.pop(), 4);
  EXPECT_FALSE(queue.peek());
}

TEST(ThreadSafeQueueTests, OverflowPublishesReplacementAndFinalDrain) {
  using namespace std::chrono_literals;
  safe::queue_t<int> queue {2};
  queue.raise(1);
  queue.raise(2);
  queue.raise(3);
  EXPECT_TRUE(queue.peek());
  EXPECT_EQ(queue.pop(0ms), 3);
  EXPECT_FALSE(queue.peek());
  EXPECT_FALSE(queue.pop(0ms));
}

TEST(ThreadSafeEventTests, StopAndResetPreserveGenerationAndAllowReuse) {
  using namespace std::chrono_literals;
  safe::event_t<int> event;
  event.raise(1);
  auto generation = event.generation();
  event.stop();
  EXPECT_FALSE(event.peek());
  EXPECT_FALSE(event.pop(0ms));
  EXPECT_FALSE(event.view(0ms));
  event.raise(2);
  EXPECT_EQ(event.generation(), generation);
  event.reset();
  EXPECT_TRUE(event.running());
  EXPECT_FALSE(event.peek());
  EXPECT_FALSE(event.view_if_newer(generation));
  event.raise(3);
  EXPECT_EQ(event.view_if_newer(generation), 3);
  EXPECT_EQ(event.view(0ms), 3);
  EXPECT_TRUE(event.peek());
  EXPECT_EQ(event.pop(0ms), 3);
  EXPECT_FALSE(event.peek());
}

TEST(ThreadSafeEventTests, SignalAndPointerPayloadsPublishTheirActualReadiness) {
  using namespace std::chrono_literals;
  safe::signal_t signal;
  signal.raise(false);
  EXPECT_FALSE(signal.peek());
  EXPECT_FALSE(signal.pop(0ms));
  signal.raise(true);
  EXPECT_TRUE(signal.peek());
  EXPECT_TRUE(signal.pop(0ms));
  EXPECT_FALSE(signal.peek());

  safe::event_t<int *> event;
  int value = 7;
  event.raise(nullptr);
  EXPECT_FALSE(event.peek());
  event.raise(&value);
  EXPECT_TRUE(event.peek());
  EXPECT_EQ(event.pop(0ms), &value);
  EXPECT_FALSE(event.peek());
}

TEST(ThreadSafeQueueTests, ConcurrentPollingDeliversEveryPublishedValueInOrder) {
  using namespace std::chrono_literals;
  constexpr int count = 2000;
  safe::queue_t<int> queue {count};
  std::thread producer {[&] {
    for (int i = 0; i < count; ++i) {
      queue.raise(i);
    }
  }};
  int received = 0;
  const auto deadline = std::chrono::steady_clock::now() + 3s;
  while (received < count && std::chrono::steady_clock::now() < deadline) {
    if (queue.peek()) {
      if (auto value = queue.pop(0ms)) {
        EXPECT_EQ(*value, received);
        ++received;
      }
    } else {
      std::this_thread::yield();
    }
  }
  producer.join();
  EXPECT_EQ(received, count);
  EXPECT_FALSE(queue.peek());
}

TEST(ThreadSafeEventTests, ConcurrentGenerationViewsMatchPublishedPayloads) {
  using namespace std::chrono_literals;
  safe::event_t<int> event;
  constexpr int count = 2000;
  std::thread producer {[&] {
    for (int i = 1; i <= count; ++i) {
      event.raise(i);
    }
  }};
  std::uint64_t generation = 0;
  const auto deadline = std::chrono::steady_clock::now() + 3s;
  while (generation < count && std::chrono::steady_clock::now() < deadline) {
    if (auto value = event.view_if_newer(generation)) {
      EXPECT_EQ(*value, generation);
    } else {
      std::this_thread::yield();
    }
  }
  producer.join();
  EXPECT_EQ(generation, count);
}

TEST(ThreadSafeQueueTests, StopWakesTimedConsumerAndReadinessWaiter) {
  using namespace std::chrono_literals;
  safe::queue_t<int> queue;
  auto consumer = std::async(std::launch::async, [&] {
    return queue.pop(2s);
  });
  auto waiter = std::async(std::launch::async, [&] {
    return queue.wait_for_data(2s);
  });
  queue.stop();
  EXPECT_EQ(consumer.wait_for(1s), std::future_status::ready);
  EXPECT_EQ(waiter.wait_for(1s), std::future_status::ready);
  EXPECT_FALSE(consumer.get());
  EXPECT_FALSE(waiter.get());
}

TEST(ThreadSafeEventTests, PopWithWakeEarlyPredicateReturnsImmediatelyOnSubscriberSignal) {
  using namespace std::chrono_literals;
  safe::event_t<int> images;
  safe::event_t<bool> idr_events;
  idr_events.subscribe([&]() -> bool {
    images.notify_waiters();
    return true;
  });

  const auto started = std::chrono::steady_clock::now();
  auto consumer = std::async(std::launch::async, [&] {
    return images.pop(2s, [&] { return idr_events.peek(); });
  });

  std::this_thread::sleep_for(15ms);
  idr_events.raise(true);

  ASSERT_EQ(consumer.wait_for(1s), std::future_status::ready);
  EXPECT_FALSE(consumer.get());
  const auto elapsed = std::chrono::steady_clock::now() - started;
  EXPECT_LT(elapsed, 500ms);

  // If the predicate is already true before waiting, pop returns immediately without sleeping.
  const auto pre_started = std::chrono::steady_clock::now();
  EXPECT_FALSE(images.pop(2s, [&] { return idr_events.peek(); }));
  EXPECT_LT(std::chrono::steady_clock::now() - pre_started, 200ms);

  // If an image is already queued, pop still delivers it even when the predicate is true.
  images.raise(42);
  auto popped = images.pop(2s, [&] { return idr_events.peek(); });
  ASSERT_TRUE(popped);
  EXPECT_EQ(*popped, 42);
}

namespace {
  struct fake_video_packet_t {
    void *channel_data = nullptr;
    int frame_index = 0;
    bool idr = false;

    [[nodiscard]] bool is_idr() const noexcept {
      return idr;
    }
  };
}  // namespace

TEST(VideoPacketQueueTests, PreIdrPurgeDropsStaleNonIdrFramesAndPreservesOtherSessions) {
  using namespace std::chrono_literals;
  using packet_ptr_t = std::unique_ptr<fake_video_packet_t>;

  auto mail = std::make_shared<safe::mail_raw_t>();
  auto packets = mail->queue<packet_ptr_t>("video_packets_test", 32, true);
  auto idr_a = mail->event<bool>("idr_a");

  int session_a_tag = 1;
  int session_b_tag = 2;
  void *session_a = &session_a_tag;
  void *session_b = &session_b_tag;

  auto make_pkt = [](void *session, int frame, bool idr) {
    return std::make_unique<fake_video_packet_t>(fake_video_packet_t {session, frame, idr});
  };

  // Queue interleaved P-frames for Session A and Session B.
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 1, false), session_a, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_b, 10, false), session_b, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 2, false), session_a, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 3, false), session_a, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_b, 11, false), session_b, idr_a).enqueued);

  // Enqueuing an IDR for Session A atomically purges only Session A's stale P-frames.
  const auto idr_res = video::packet_queue::enqueue(packets, make_pkt(session_a, 4, true), session_a, idr_a);
  EXPECT_TRUE(idr_res.enqueued);
  EXPECT_FALSE(idr_res.overflowed);
  EXPECT_EQ(idr_res.discarded, 3u);
  EXPECT_FALSE(idr_a->peek());

  // Pop order: Session B's untouched P-frames (10, 11), then Session A's fresh IDR (4).
  auto p1 = packets->pop(0ms);
  ASSERT_TRUE(p1);
  EXPECT_EQ(p1->channel_data, session_b);
  EXPECT_EQ(p1->frame_index, 10);

  auto p2 = packets->pop(0ms);
  ASSERT_TRUE(p2);
  EXPECT_EQ(p2->channel_data, session_b);
  EXPECT_EQ(p2->frame_index, 11);

  auto p3 = packets->pop(0ms);
  ASSERT_TRUE(p3);
  EXPECT_EQ(p3->channel_data, session_a);
  EXPECT_EQ(p3->frame_index, 4);
  EXPECT_TRUE(p3->is_idr());
  EXPECT_FALSE(packets->pop(0ms));

  // Explicit IDR-request purge drops only queued non-IDR packets for that session.
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 5, true), session_a, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 6, false), session_a, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_b, 12, false), session_b, idr_a).enqueued);
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 7, false), session_a, idr_a).enqueued);

  EXPECT_EQ(video::packet_queue::purge_non_idr(packets, session_a), 2u);

  auto q1 = packets->pop(0ms);
  ASSERT_TRUE(q1);
  EXPECT_EQ(q1->channel_data, session_a);
  EXPECT_EQ(q1->frame_index, 5);
  EXPECT_TRUE(q1->is_idr());

  auto q2 = packets->pop(0ms);
  ASSERT_TRUE(q2);
  EXPECT_EQ(q2->channel_data, session_b);
  EXPECT_EQ(q2->frame_index, 12);
  EXPECT_FALSE(packets->pop(0ms));
}

TEST(VideoPacketQueueTests, PreIdrPurgePreservesAllIntraProResFrames) {
  using namespace std::chrono_literals;
  using packet_ptr_t = std::unique_ptr<fake_video_packet_t>;

  auto mail = std::make_shared<safe::mail_raw_t>();
  auto packets = mail->queue<packet_ptr_t>("prores_packets_test", 32, true);
  auto idr_ev = mail->event<bool>("prores_idr");

  int session_tag = 1;
  void *session = &session_tag;

  // ProRes marks every frame is_idr() == true; normal queuing must not drop prior frames.
  for (int i = 1; i <= 3; ++i) {
    const auto res = video::packet_queue::enqueue(
      packets,
      std::make_unique<fake_video_packet_t>(fake_video_packet_t {session, i, true}),
      session,
      idr_ev
    );
    EXPECT_TRUE(res.enqueued);
    EXPECT_FALSE(res.overflowed);
    EXPECT_EQ(res.discarded, 0u);
  }

  for (int i = 1; i <= 3; ++i) {
    auto pkt = packets->pop(0ms);
    ASSERT_TRUE(pkt);
    EXPECT_EQ(pkt->frame_index, i);
  }
  EXPECT_FALSE(packets->pop(0ms));
}

TEST(VideoPacketQueueTests, OverflowRequestsIdrAndIsolatesOtherSessions) {
  using namespace std::chrono_literals;
  using packet_ptr_t = std::unique_ptr<fake_video_packet_t>;

  auto mail = std::make_shared<safe::mail_raw_t>();
  auto packets = mail->queue<packet_ptr_t>("overflow_video_packets_test", 32, true);
  auto idr_a = mail->event<bool>("overflow_idr_a");
  auto idr_b = mail->event<bool>("overflow_idr_b");

  int session_a_tag = 1;
  int session_b_tag = 2;
  void *session_a = &session_a_tag;
  void *session_b = &session_b_tag;

  auto make_pkt = [](void *session, int frame, bool idr) {
    return std::make_unique<fake_video_packet_t>(fake_video_packet_t {session, frame, idr});
  };

  // Fill 32-entry queue with 28 packets from Session A and 4 packets from Session B.
  ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, 1, true), session_a, idr_a).enqueued);
  for (int i = 2; i <= 28; ++i) {
    ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_a, i, false), session_a, idr_a).enqueued);
  }
  for (int i = 100; i < 104; ++i) {
    ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_b, i, false), session_b, idr_b).enqueued);
  }
  EXPECT_FALSE(idr_a->peek());
  EXPECT_FALSE(idr_b->peek());

  // 33rd packet (P-frame for Session A) triggers overflow:
  // - Session A's 28 stale queued packets are purged
  // - incoming P-frame (29) is dropped (predecessors gone)
  // - idr_a is raised for recovery
  // - Session B's 4 queued packets stay completely intact!
  const auto ovf = video::packet_queue::enqueue(packets, make_pkt(session_a, 29, false), session_a, idr_a);
  EXPECT_TRUE(ovf.overflowed);
  EXPECT_FALSE(ovf.enqueued);
  EXPECT_EQ(ovf.discarded, 28u);
  EXPECT_TRUE(idr_a->peek());
  EXPECT_FALSE(idr_b->peek());
  idr_a->pop();

  for (int i = 100; i < 104; ++i) {
    auto pkt = packets->pop(0ms);
    ASSERT_TRUE(pkt);
    EXPECT_EQ(pkt->channel_data, session_b);
    EXPECT_EQ(pkt->frame_index, i);
  }
  EXPECT_FALSE(packets->pop(0ms));

  // If Session B alone fills all 32 slots, an overflowing Session A packet requests
  // IDR for Session A without wiping Session B's queue.
  for (int i = 1; i <= 32; ++i) {
    ASSERT_TRUE(video::packet_queue::enqueue(packets, make_pkt(session_b, i, false), session_b, idr_b).enqueued);
  }
  const auto blocked = video::packet_queue::enqueue(packets, make_pkt(session_a, 50, true), session_a, idr_a);
  EXPECT_TRUE(blocked.overflowed);
  EXPECT_FALSE(blocked.enqueued);
  EXPECT_EQ(blocked.discarded, 0u);
  EXPECT_TRUE(idr_a->peek());
  EXPECT_FALSE(idr_b->peek());
  idr_a->pop();

  // When Session B pushes an IDR onto its own 32 queued P-frames, pre-purge clears
  // all 32 stale P-frames BEFORE the overflow check and enqueues the IDR immediately.
  const auto recovered = video::packet_queue::enqueue(packets, make_pkt(session_b, 33, true), session_b, idr_b);
  EXPECT_TRUE(recovered.enqueued);
  EXPECT_FALSE(recovered.overflowed);
  EXPECT_EQ(recovered.discarded, 32u);
  EXPECT_FALSE(idr_b->peek());
  auto front = packets->pop(0ms);
  ASSERT_TRUE(front);
  EXPECT_EQ(front->channel_data, session_b);
  EXPECT_EQ(front->frame_index, 33);
  EXPECT_TRUE(front->is_idr());
  EXPECT_FALSE(packets->pop(0ms));
}
