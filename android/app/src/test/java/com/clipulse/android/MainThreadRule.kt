package com.clipulse.android

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.MainCoroutineDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.rules.TestWatcher
import org.junit.runner.Description
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.coroutines.CoroutineContext

/**
 * `Dispatchers.Main` as it is on a device: one thread, on which `Main.immediate` runs in place.
 *
 * For tests whose view models wait for real IO threads. With [MainDispatcherRule] a coroutine
 * goes on in whatever thread finished its work, so two of them can change one view model's
 * state at the same moment, which the app's never do. Such a test also calls the view models
 * on this thread (`withContext(Dispatchers.Main)`), and never blocks it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class MainThreadRule : TestWatcher() {

    private lateinit var executor: ExecutorService

    override fun starting(description: Description) {
        lateinit var thread: Thread
        executor = Executors.newSingleThreadExecutor { work ->
            Thread(work, "test-main").apply { isDaemon = true }.also { thread = it }
        }
        executor.submit {}.get() // the thread exists
        Dispatchers.setMain(OneThread(executor, thread))
    }

    override fun finished(description: Description) {
        Dispatchers.resetMain()
        executor.shutdown()
    }

    private class OneThread(private val executor: ExecutorService, private val thread: Thread) : MainCoroutineDispatcher() {

        override fun dispatch(context: CoroutineContext, block: Runnable) = executor.execute(block)

        override val immediate: MainCoroutineDispatcher = object : MainCoroutineDispatcher() {
            override val immediate: MainCoroutineDispatcher get() = this
            override fun isDispatchNeeded(context: CoroutineContext) = Thread.currentThread() !== thread
            override fun dispatch(context: CoroutineContext, block: Runnable) = executor.execute(block)
        }
    }
}
