package host

import (
	"sync"

	"github.com/andrewloable/HoleBridge/internal/protocol"
)

// replyQueue is a session's queue of the replies its udp services send on the channel, as datagram messages
// (message 10). It holds one byte budget for the whole session, the ordered datagram queue of the limits
// (docs/architecture.md, Limits), and one goroutine sends its replies in order, so the channel never stalls a
// flow. A reply that finds the queue full is dropped, as UDP drops it.
//
// The reply being sent is not counted against the budget. It is taken at offer time, not when the drainer
// wakes, so how many replies fit does not depend on goroutine scheduling: the replies behind it count.
type replyQueue struct {
	limit   int                     // payload bytes the queue holds, not counting the reply being sent
	send    func(protocol.Datagram) // carries one reply on the channel
	mu      sync.Mutex
	cond    *sync.Cond          // wakes the drainer
	sending *protocol.Datagram  // the reply being sent, or nil; when nil, items is empty
	items   []protocol.Datagram // replies waiting behind sending, in order
	queued  int                 // payload bytes in items
	offered int                 // replies offered, taken or dropped
	closed  bool
}

// newReplyQueue returns an empty queue of limit bytes that sends with send, and starts its drainer.
func newReplyQueue(limit int, send func(protocol.Datagram)) *replyQueue {
	q := &replyQueue{limit: limit, send: send}
	q.cond = sync.NewCond(&q.mu)
	go q.drain()
	return q
}

// offer queues a copy of a reply for flow, or drops it when the queue has no room for it. A reply offered while
// nothing is being sent becomes the reply being sent, whether or not the drainer has run yet. The payload may be
// reused as soon as offer returns.
func (q *replyQueue) offer(flow uint64, payload []byte) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.offered++
	if q.closed {
		return
	}
	switch {
	case q.sending == nil && len(payload) <= q.limit:
		d := protocol.Datagram{Flow: flow, Payload: append([]byte(nil), payload...)}
		q.sending = &d
		q.cond.Signal()
	case q.queued+len(payload) <= q.limit:
		q.items = append(q.items, protocol.Datagram{Flow: flow, Payload: append([]byte(nil), payload...)})
		q.queued += len(payload)
	}
}

// drain sends the replies one at a time, in order, until the queue closes.
func (q *replyQueue) drain() {
	q.mu.Lock()
	for {
		for q.sending == nil && !q.closed {
			q.cond.Wait()
		}
		if q.closed {
			q.mu.Unlock()
			return
		}
		d := *q.sending
		q.mu.Unlock()
		q.send(d)
		q.mu.Lock()
		q.sending = nil
		if len(q.items) > 0 {
			next := q.items[0]
			q.items = q.items[1:]
			q.queued -= len(next.Payload)
			q.sending = &next
		}
	}
}

// close drops the queued replies and stops the drainer after its current send.
func (q *replyQueue) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.closed = true
	q.items, q.queued = nil, 0
	q.cond.Broadcast()
}

// offers returns how many replies have been offered to the queue, taken or dropped.
func (q *replyQueue) offers() int {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.offered
}
