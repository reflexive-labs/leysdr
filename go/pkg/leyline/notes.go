// SPDX-License-Identifier: Apache-2.0

package leyline

import (
	"context"
	"strings"

	leylinev1 "github.com/reflexive-labs/leysdr/go/gen/leyline/v1"
)

// NoteURI is a note's resource: ley://notes/<name>.
func NoteURI(name string) string { return "ley://notes/" + NoteName(name) }

// NoteName is the name in a note reference, which is a bare name or its
// ley://notes/ uri.
func NoteName(ref string) string { return strings.TrimPrefix(ref, "ley://notes/") }

// ListNotes returns the notes the daemon keeps, newest change first, as
// resources of kind NOTE.
func (c *Client) ListNotes(ctx context.Context) ([]*leylinev1.Resource, error) {
	resp, err := c.Resources.ListResources(ctx, &leylinev1.ListResourcesRequest{Kind: leylinev1.ResourceKind_NOTE})
	if err != nil {
		return nil, err
	}
	return resp.GetResources(), nil
}
