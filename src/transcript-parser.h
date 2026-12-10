// The state of transcript.c's parser, shared with transcript-state.c, which saves and loads it.
// Private to those two files.
#pragma once
#include "hud.h"

#define VEC(T) struct { T *p; int32_t n, cap; }

typedef VEC(Tool) ToolVec;
typedef VEC(Agent) AgentVec;
typedef VEC(Todo) TodoVec;
typedef VEC(us) StrVec;

// Every field but r and took_clock is saved; a field added here must be added to the layout in
// transcript-state.c as well.
typedef struct {
    omap tools, agents, skills, mcp, mcp_err, completions, usage, task_idx;
    omap agent_ids;  // agentIdToToolUseId: a subagent's id to the index of its entry in agents
    omap turn;       // turnIds: the ids in usage that the latest turn's responses carry
    ToolVec toolv;
    AgentVec agentv;
    StrVec skillv, mcpv, errv;
    TodoVec todos;
    bool has_idless;
    double idless[4];
    double settled[4];
    double turn_settled[4];  // the latest turn's usage without an id, or evicted from usage
    bool turn_pending;       // a prompt came after the latest turn's responses; the next response starts a turn
    unsigned objects;
    int64_t tasks_created;  // TaskCreate calls so far, which number their tasks 1, 2, 3...
    bool took_clock;  // a line parsed by this refresh took the refresh's clock (on_line)
    Transcript *r;
} Parser;

// Drops what the maps deleted, before a save; see transcript.c.
void parser_compact(Parser *s);
