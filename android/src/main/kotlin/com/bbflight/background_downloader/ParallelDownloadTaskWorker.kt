package com.bbflight.background_downloader

import android.content.Context
import androidx.work.WorkerParameters

/**
 * Deprecated WorkManager forwarding shim retained for pre-upgrade enqueued jobs.
 */
@Deprecated("Use TransferWorker directly")
class ParallelDownloadTaskWorker(context: Context, params: WorkerParameters) :
    TransferWorker(context, params) {
    override fun createRunner(): TaskRunner = ParallelDownloadTaskRunner(this)
}
