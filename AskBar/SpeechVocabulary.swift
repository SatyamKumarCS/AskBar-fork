//
//  SpeechVocabulary.swift
//  AskBar
//
//  One list of technical terms used as recognition hints everywhere speech
//  is transcribed, so spoken acronyms ("S-RAM", "D-RAM") come out as SRAM /
//  DRAM instead of "SM" / "DM":
//
//  • push-to-talk dictation: SFSpeechRecognizer `contextualStrings`
//    (Apple's guidance: short phrases, no more than 100 in total)
//  • offline Qwen3-ASR: the short context prompt (MeetingLanguageMode)
//  • Groq / WhisperKit: the Whisper prompt
//

import Foundation

enum SpeechVocabulary {
    static let technicalTerms: [String] = Array([
        // Memory / hardware / OS
        "SRAM", "DRAM", "RAM", "cache", "L1 cache", "L2 cache",
        "CPU", "GPU", "pipelining", "virtual memory",
        "paging", "TLB", "page fault", "thrashing", "deadlock",
        "semaphore", "mutex", "race condition", "context switch", "kernel",
        "multithreading", "interrupt", "DMA",
        // Networking
        "TCP", "UDP", "HTTP", "HTTPS", "DNS", "DHCP", "OSI model",
        "TLS", "SSL", "NAT", "VPN", "gRPC",
        // Databases
        "DBMS", "RDBMS", "SQL", "NoSQL", "MySQL", "PostgreSQL", "MongoDB",
        "ACID", "normalization", "indexing", "B-tree", "sharding", "JOIN",
        // DSA / programming
        "OOP", "BFS", "DFS", "dynamic programming", "hash map",
        "linked list", "binary search", "heap", "trie", "LRU cache",
        "Big O", "recursion", "polymorphism", "inheritance", "encapsulation",
        "abstraction", "JVM", "Swift", "Python",
        // Web / cloud / tools
        "API", "REST", "GraphQL", "JSON", "JWT", "OAuth", "CORS",
        "React", "Node.js", "Next.js", "Express", "TypeScript", "JavaScript",
        "Docker", "Kubernetes", "AWS", "CI/CD", "Git", "GitHub", "microservices",
        "Redis", "Kafka", "load balancer",
        // AI / ML
        "LLM", "RAG", "embedding", "token", "LangChain", "LangGraph",
        "CNN", "RNN", "NLP",
    ].prefix(100))

    /// Short list for the offline Qwen3-ASR context prompt. The prompt is
    /// decoded with every utterance, so it stays this short.
    static let offlinePromptTerms = [
        "API", "JSON", "GitHub", "Swift", "Python", "TypeScript", "React", "Docker",
        "AWS", "LLM", "RAG", "embedding", "token", "SRAM", "DRAM", "LangChain",
        "LangGraph", "Kubernetes", "PostgreSQL", "gRPC"
    ]

    /// Short prompt for on-device WhisperKit. Prompt tokens are decoded
    /// locally, so length costs latency: measured ~1.0 s → 2.2 s per question
    /// with the full prompt, ~1.25 s with this one.
    static let whisperKitPrompt = "Technical interview: SRAM, DRAM, DBMS, OOP, SQL, NoSQL, API, REST, TCP, UDP, DNS, BFS, DFS, LRU cache, Kubernetes."

    /// Full prompt for Groq (cloud): primes the spelling of tech terms. Kept
    /// under Whisper's 224-token prompt limit.
    static let whisperPrompt: String = {
        var prompt = "Technical interview question about"
        var separator = " "
        for term in technicalTerms {
            let next = prompt + separator + term
            if next.count > 420 { break }
            prompt = next
            separator = ", "
        }
        return prompt + "."
    }()
}
