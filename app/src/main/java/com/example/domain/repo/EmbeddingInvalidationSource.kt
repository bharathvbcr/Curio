package com.example.domain.repo

/**
 * Allows in-memory vector caches (such as [com.example.data.embedding.SemanticRetrievalEngine])
 * to be notified whenever persisted bookmark embeddings are added, updated, cleared, or deleted.
 */
interface EmbeddingInvalidationSource {
    fun addEmbeddingInvalidationListener(listener: () -> Unit)
    fun removeEmbeddingInvalidationListener(listener: () -> Unit)
}
