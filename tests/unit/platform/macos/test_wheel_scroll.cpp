#include "src/platform/macos/wheel_scroll.h"

#include <cmath>
#include <gtest/gtest.h>

using platf::wheel_scroll_policy::drag_gain;
using platf::wheel_scroll_policy::drag_step;
using platf::wheel_scroll_policy::is_discrete_wheel_delta;

TEST(MacosWheelScroll, DragStepConvergesExactIntegerAndHalfPixelTargets) {
  for (double target : {0.5, -0.5, 1.0, -1.0, 17.4, -23.6}) {
    std::int64_t emitted = 0;
    emitted += drag_step(target, emitted, drag_gain);
    EXPECT_EQ(emitted, std::llround(target));
    EXPECT_EQ(drag_step(target, emitted, drag_gain), 0);
  }
}

TEST(MacosWheelScroll, ClassifiesSingleAndBatchedWheelClicksImmediatelyAsDiscrete) {
  // Single and batched mouse wheel detents (120, 240, 360) classify as discrete immediately.
  EXPECT_TRUE(is_discrete_wheel_delta(120, false));
  EXPECT_TRUE(is_discrete_wheel_delta(-120, false));
  EXPECT_TRUE(is_discrete_wheel_delta(240, false));
  EXPECT_TRUE(is_discrete_wheel_delta(-360, false));

  // Sub-detent continuous trackpad deltas are never discrete.
  EXPECT_FALSE(is_discrete_wheel_delta(15, false));
  EXPECT_FALSE(is_discrete_wheel_delta(-42, false));
  EXPECT_FALSE(is_discrete_wheel_delta(125, false));

  // A rare 120-unit sample arriving mid-gesture stays continuous instead of aborting the swipe.
  EXPECT_FALSE(is_discrete_wheel_delta(120, true));
  EXPECT_FALSE(is_discrete_wheel_delta(-240, true));
}

TEST(MacosWheelScroll, DistinguishesImplicitAndExplicitPhaseTimeoutsAndMomentumThresholds) {
  EXPECT_EQ(platf::wheel_scroll_policy::scroll_idle_timeout(false), std::chrono::milliseconds(85));
  EXPECT_EQ(platf::wheel_scroll_policy::scroll_idle_timeout(true), std::chrono::milliseconds(600));

  EXPECT_FALSE(platf::wheel_scroll_policy::allows_momentum_start(1, 20.0, false));
  EXPECT_FALSE(platf::wheel_scroll_policy::allows_momentum_start(2, 9.5, false));
  EXPECT_TRUE(platf::wheel_scroll_policy::allows_momentum_start(2, 10.0, false));

  EXPECT_FALSE(platf::wheel_scroll_policy::allows_momentum_start(0, 20.0, true));
  EXPECT_FALSE(platf::wheel_scroll_policy::allows_momentum_start(1, 5.5, true));
  EXPECT_TRUE(platf::wheel_scroll_policy::allows_momentum_start(1, 6.0, true));
}
