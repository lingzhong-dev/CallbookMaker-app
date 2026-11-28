package com.livecall.studio

import androidx.core.content.FileProvider

/**
 * Dedicated FileProvider subclass for sharing downloaded APK installers without
 * colliding with FileProvider declarations from third-party Flutter plugins.
 */
class UpdateFileProvider : FileProvider()
