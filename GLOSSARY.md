# Mailbox Relay

Mailbox Relay carries read-status changes from the **Primary mailbox** to the **Secondary mailbox**, which supplies mail for the digest.

## Language

**Primary mailbox**:
The Gmail mailbox where the user reads and manages their mail.

**Secondary mailbox**:
The Gmail mailbox that receives forwarded mail from the **Primary mailbox** and supplies messages for the digest.

**Initial indexing**:
The first scan of both mailboxes to establish which messages form a unique **Message pair**. It includes archived messages, Spam and Trash so that duplicate copies count toward uniqueness.

**Message pair**:
One message in the **Primary mailbox** and one message in the **Secondary mailbox** that uniquely share the same message identity, whether forwarded or delivered directly.

**Read-status change**:
A transition from read to unread or unread to read on an existing message in the **Primary mailbox**.

**Read-status mismatch**:
A difference in read status between the two messages in a **Message pair**.

**Pending update**:
A **Read-status change** awaiting application to its counterpart in the **Secondary mailbox**.

**Checkpoint**:
The position in the **Primary mailbox** history from which the relay resumes checking for changes.

**History gap**:
A period of changes in the **Primary mailbox** that Gmail can no longer supply from the relay's **Checkpoint**.

**Disconnected**:
The relay has stopped syncing and removed its local access to both mailboxes. It retains the **Checkpoint** and **Pending updates** for reconnection to the same mailbox pair.
