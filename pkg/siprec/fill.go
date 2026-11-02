package siprec

import "strings"

// CallingParticipantHeader is the SIP header an SRC (or an SBC manipulation
// rule in front of it) can set to supply a fallback participant when the
// rs-metadata carries none.
const CallingParticipantHeader = "X-Calling-Participant"

// CallingParticipantID is the participant_id given to the participant built
// from CallingParticipantHeader.
const CallingParticipantID = "calling-participant"

// Values recorded in RSMetadata.FilledFields.
const (
	FilledSessionID   = "session_id"
	FilledParticipant = "participant"
)

// FillContext carries the SIP signalling values used to complete rs-metadata
// that a non-compliant SRC left incomplete.
type FillContext struct {
	// CallID is the SIP Call-ID of the dialog. It stays the same across digest
	// challenges and re-INVITEs, so it is a stable recording session ID.
	CallID string

	// CallingParticipant is the raw X-Calling-Participant header value
	// (name-addr or bare URI).
	CallingParticipant string
}

// FillMissing completes metadata that lacks a recording session ID or
// participants, using values from the SIP signalling. Values already present
// in the metadata are never overwritten. What was filled is recorded in
// m.FilledFields.
func FillMissing(m *RSMetadata, ctx FillContext) {
	if m == nil {
		return
	}

	if callID := strings.TrimSpace(ctx.CallID); strings.TrimSpace(m.SessionID) == "" && callID != "" {
		m.SessionID = callID

		// A lone <session> without an ID can only be this session; with
		// several we cannot tell which one is meant, so leave them alone.
		if len(m.Sessions) == 0 {
			m.Sessions = append(m.Sessions, RSSession{ID: callID})
		} else if len(m.Sessions) == 1 && strings.TrimSpace(m.Sessions[0].ID) == "" {
			m.Sessions[0].ID = callID
		}

		if strings.TrimSpace(m.SessionRecordingAssoc.SessionID) == "" {
			m.SessionRecordingAssoc.SessionID = callID
			if strings.TrimSpace(m.SessionRecordingAssoc.CallID) == "" {
				m.SessionRecordingAssoc.CallID = callID
			}
		}

		for i := range m.ParticipantSessionAssoc {
			if strings.TrimSpace(m.ParticipantSessionAssoc[i].SessionID) == "" {
				m.ParticipantSessionAssoc[i].SessionID = callID
			}
		}

		m.FilledFields = append(m.FilledFields, FilledSessionID)
	}

	if len(m.Participants) == 0 {
		if display, uri := parseNameAddr(ctx.CallingParticipant); uri != "" {
			m.Participants = append(m.Participants, RSParticipant{
				ID:          CallingParticipantID,
				Name:        display,
				DisplayName: display,
				Aor:         []Aor{{Value: uri}},
			})
			m.FilledFields = append(m.FilledFields, FilledParticipant)
		}
	}
}

// parseNameAddr splits a SIP name-addr (`"Alice" <sip:alice@example.com>;tag=x`)
// into its display name and URI. A value without angle brackets is returned
// as the URI.
func parseNameAddr(value string) (display, uri string) {
	value = strings.TrimSpace(value)
	if lt := strings.Index(value, "<"); lt >= 0 {
		if gt := strings.Index(value[lt:], ">"); gt > 0 {
			display = strings.Trim(strings.TrimSpace(value[:lt]), `"`)
			return display, strings.TrimSpace(value[lt+1 : lt+gt])
		}
	}
	return "", value
}
