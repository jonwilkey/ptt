package com.example.ptt.push

import com.example.ptt.crypto.PageKind

/** What this phone knew about a page it sent: its [kind] and the receiver's [name] from the verified roster. */
data class SentPage(val kind: PageKind, val name: String?)

/**
 * The pages this phone sent, most recent few, in memory: a `page_answered` that arrives after the sender's row is
 * gone (End raced the answer, or a repeated push) still says the right thing for a call or text page. Lost on
 * process death, which only matters for a push arriving after that.
 */
class SentPages {
    private val pages = LinkedHashMap<String, SentPage>()

    @Synchronized
    fun add(pageId: String, page: SentPage) {
        pages[pageId] = page
        if (pages.size > MEMORY) pages.remove(pages.keys.first())
    }

    @Synchronized
    fun get(pageId: String): SentPage? = pages[pageId]

    private companion object {
        const val MEMORY = 16
    }
}
