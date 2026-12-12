---- MODULE Queue ----
\* sync: 4585ab13aaf92b1319cb08bef1f2c1feefa513e0
EXTENDS Naturals, Sequences
CONSTANTS Attempts, Budget
\* anchor tried: model-only — assigns unique submission IDs
\* anchor accepted: model-only — history of successful appends
\* anchor completed: model-only — history of completed writes including errors
\* anchor queue: src/infrastructure/posix/native.c:466-468@4585ab1
\* anchor active: src/infrastructure/posix/native.c:425-430@4585ab1
\* anchor used: src/infrastructure/posix/native.c:469@4585ab1
\* anchor count: src/infrastructure/posix/native.c:432@4585ab1
\* anchor failures: src/infrastructure/posix/native.c:433@4585ab1
VARIABLES tried, accepted, completed, queue, active, used, count, failures
vars == <<tried, accepted, completed, queue, active, used, count, failures>>
Init == /\ tried = 0 /\ accepted = <<>> /\ completed = <<>>
        /\ queue = <<>> /\ active = <<>> /\ used = 0 /\ count = 0 /\ failures = 0

\* anchor Submit: src/infrastructure/posix/native.c:444-474@4585ab1
Submit == /\ tried < Attempts
          /\ tried' = tried + 1
          /\ \E cost \in 1..Budget :
              LET item == <<tried + 1, cost>> IN
              IF used + cost <= Budget
              THEN /\ queue' = Append(queue, item)
                   /\ used' = used + cost
                   /\ accepted' = Append(accepted, item)
              ELSE UNCHANGED <<queue, used, accepted>>
          /\ UNCHANGED <<completed, active, count, failures>>

\* anchor Take: src/infrastructure/posix/native.c:423-428@4585ab1
Take == /\ Len(active) = 0 /\ Len(queue) > 0
        /\ active' = <<Head(queue)>>
        /\ queue' = Tail(queue)
        /\ UNCHANGED <<used, tried, accepted, completed, count, failures>>

\* anchor Finish: src/infrastructure/posix/native.c:430-435@4585ab1
Finish == /\ Len(active) > 0
          /\ \E ok \in BOOLEAN :
              /\ failures' = failures + (IF ok THEN 0 ELSE 1)
              /\ count' = count + 1
          /\ used' = used - Head(active)[2]
          /\ completed' = completed \o active
          /\ active' = Tail(active)
          /\ UNCHANGED <<tried, accepted, queue>>

\* anchor Done: model-only — terminal stutter after the last write
Done == /\ tried = Attempts /\ Len(queue) = 0 /\ Len(active) = 0
        /\ UNCHANGED vars
Next == \/ Submit
        \/ Take
        \/ Finish
        \/ Done

RECURSIVE Cost(_)
Cost(s) == IF s = <<>> THEN 0 ELSE Head(s)[2] + Cost(Tail(s))
Capacity == used <= Budget
Accounting == used = Cost(active \o queue)
FIFO == accepted = completed \o active \o queue
Processed == count = Len(completed)
====
