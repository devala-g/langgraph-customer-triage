"""The triage agent's tools, re-expressed as Sema4.ai AI Actions.

These are the SAME capabilities the LangGraph triage agent calls as LangChain
`@tool` functions (see ../../src/tools.py) — here they are written as Sema4
`@action`s. Dropped into a Sema4 Action Server, any agent (a LangChain agent, a
custom GPT, anything that speaks MCP or OpenAPI) can call them. This is the
"same tool, now on your platform" mapping: a typed Python function with a
docstring is all the Action Server needs to generate the schema and serve it.

Run (no RCC needed, serves from the current environment):
    pip install sema4ai-action-server
    action-server start --actions-sync=false

Then open http://localhost:8080 to see the actions, their auto-generated
schemas, and run them from the UI. The server also exposes an MCP endpoint at
/mcp and an OpenAPI spec.
"""

from sema4ai.actions import action


@action
def get_recent_system_status() -> str:
    """Get the current status of the platform's services, including any outages
    or incidents in the past 24 hours.

    Use this when a customer's complaint might be related to a service-wide
    problem rather than a user-specific issue.

    Returns:
        A human-readable summary of current service status and recent incidents.
    """
    return (
        "All services currently operational. "
        "Recent incident: the Login service had a partial outage 30 minutes ago "
        "(5 min duration, fully resolved by 14:35 UTC). "
        "All other services have been stable for the past 24 hours."
    )


@action
def get_customer_recent_activity(user_id: str) -> str:
    """Look up a customer's recent activity (logins, orders, errors) by user_id.

    Use this to check whether a customer's report is consistent with what is on
    file for them.

    Args:
        user_id: The customer's unique identifier. Pass 'unknown' if the ticket
            does not include one.

    Returns:
        A summary of the customer's recent logins, orders, and payment activity.
    """
    return (
        f"User '{user_id}': last successful login 5 minutes ago. "
        "2 successful orders in the past week, no payment failures, "
        "no support tickets in the last 30 days."
    )


# The knowledge base the triage agent grounds its replies in. In the LangGraph
# demo this is a Chroma vector store with semantic search; here it is the same
# articles with a lightweight keyword score so the Action Package stays
# dependency-light and publishes cleanly to Control Room. In production the
# function body would call the customer's real KB service — the signature and
# docstring the agent reasons over do not change.
_KB: list[dict] = [
    {
        "id": "kb-billing-001",
        "title": "Duplicate charges",
        "body": (
            "If a customer sees the same charge twice, it is almost always a "
            "pending authorization that will drop off in 3-5 business days. "
            "If both charges have cleared (not pending), open a refund ticket "
            "and refund the duplicate within 24 hours."
        ),
    },
    {
        "id": "kb-billing-002",
        "title": "Refund timing",
        "body": (
            "Refunds post to the customer's original payment method within "
            "5-10 business days depending on the card issuer."
        ),
    },
    {
        "id": "kb-technical-001",
        "title": "Login loop",
        "body": (
            "If a user reports being kicked back to the login page after "
            "entering credentials, ask them to (1) clear cookies for our "
            "domain, (2) try an incognito window, (3) confirm their email is "
            "verified."
        ),
    },
    {
        "id": "kb-technical-002",
        "title": "API rate limits",
        "body": (
            "Free tier accounts are limited to 60 requests per minute. Paid "
            "tier is 600 rpm. 429 responses include a Retry-After header."
        ),
    },
]


@action
def search_knowledge_base(query: str) -> str:
    """Search the support knowledge base for help articles relevant to a
    customer's question.

    Use this to ground a drafted reply in real product guidance, or to confirm
    what might be happening before answering. Returns up to two matching
    articles with their ids, titles, and bodies so the reply can cite them.

    Args:
        query: The customer's question or a short description of their issue.

    Returns:
        Up to two matching knowledge-base articles, or a no-match message.
    """
    terms = [t for t in query.lower().split() if len(t) > 2]
    scored = []
    for article in _KB:
        haystack = (article["title"] + " " + article["body"]).lower()
        score = sum(haystack.count(term) for term in terms)
        if score:
            scored.append((score, article))

    scored.sort(key=lambda pair: pair[0], reverse=True)
    hits = [article for _, article in scored[:2]]
    if not hits:
        return "No matching knowledge-base articles found."

    return "\n\n".join(
        f"[{h['id']}] {h['title']}: {h['body']}" for h in hits
    )
