# Diagrams for tests/mermaid.lua

Run `nvim -l tests/mermaid.lua tests/mermaid.md` to draw them.

A decision, a cycle and a chain, top down.

```mermaid
flowchart TD
    Start([Receive order]) --> Check{In stock?}
    Check -->|Yes| Pack[Pack the box]
    Check -->|No| Order[Order from supplier]
    Order --> Wait[Wait for delivery]
    Wait --> Check
    Pack --> Ship[Ship it] --> Done([Done])
```

Labels, `&`, the three line styles and `<-->`, left to right.

```mermaid
flowchart LR
    Web[Web app] & Mobile[Mobile app] -->|HTTPS request| Gateway{{API gateway}}
    Gateway -- validated call --> Orders[(Orders service)]
    Gateway -. metrics .-> Monitor[Monitoring]
    Orders ==>|writes rows that are long enough to wrap| DB[(Database)]
    Orders <--> Cache[Cache]
```

A state diagram with `[*]` and a composite state.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Running: start
    state Running {
        [*] --> Loading
        Loading --> Working: loaded
        Working --> [*]
    }
    Running --> Idle: finished
    Running --> Failed: error
    Failed --> [*]
```

Bottom up, with an edge that has no arrowhead.

```mermaid
flowchart BT
    A[Base] --> B(Middle)
    A ==> C{Choice}
    B -.-> D((Top))
    C -- yes --> D
    C ---|plain| E
```

Right to left, with an edge back.

```mermaid
flowchart RL
    A[Start here] -->|go| B[Next] --> C[End]
    C -. back .-> A
```

Nested subgraphs, a direction of their own, and edges to a subgraph.

```mermaid
flowchart TD
    subgraph outer [Outer box]
        direction LR
        subgraph inner [Inner]
            x --> y
        end
        z --> inner
    end
    q --> outer
    outer --> r
```

Edges that cross the frames of subgraphs.

```mermaid
flowchart LR
    subgraph one
        a1 --> a2
    end
    subgraph two
        b1 --> b2
    end
    a2 -->|across| b1
    one --> c
    two ----> d
    a1 & a2 --> e
```

Edges from a node to itself.

```mermaid
flowchart TD
    A[Poll the queue] -->|empty| A
    A --> B[Handle job]
    B -.-> B
```

Wide characters, `<br>`, a long label that wraps, and styling statements, which draw nothing.

```mermaid
flowchart TD
    A["受付<br/>フォーム"] -->|"確認する"| B{{"内容は正しいか"}}
    B --> C[/この箱の文は長いので、決まった幅で折り返して描く/] & D>旗]
    C & D --> F[(保存)]
    classDef done fill:#fff;
    class F done;
    style C fill:#000
```

A nested composite state, a description, and a transition from a state to itself, left to right.

```mermaid
stateDiagram
    direction LR
    state "Waiting for input" as W
    [*] --> W
    W --> Active: key
    Active : Doing the work
    state Active {
        direction TB
        [*] --> Parse
        Parse --> Run
        Run --> Run: step
        Run --> [*]
    }
    Active --> W: done
    Active --> [*]: quit
```

Syntax that is not drawn shows as source: a fork, and an edge that ends in a circle.

```mermaid
stateDiagram-v2
    [*] --> A
    state fork <<fork>>
    A --> fork
```

```mermaid
flowchart TD
    A --o B
```
