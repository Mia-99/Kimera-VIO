/* ----------------------------------------------------------------------------
 * Copyright 2017, Massachusetts Institute of Technology,
 * Cambridge, MA 02139
 * All Rights Reserved
 * Authors: Luca Carlone, et al. (see THANKS for the full author list)
 * See LICENSE for the license information
 * -------------------------------------------------------------------------- */

/**
 * @file   ImuPacketCache.h
 * @brief  Cached raw IMU packets for a frame interval.
 * @author 
 */

#pragma once

#include "kimera-vio/common/vio_types.h"
#include "kimera-vio/imu-frontend/ImuFrontend-definitions.h"

namespace VIO {

struct ImuPacketCache {
  Timestamp timestamp;
  ImuStampS imu_stamps;
  ImuAccGyrS imu_acc_gyrs;
};

}  // namespace VIO
