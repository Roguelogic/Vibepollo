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
