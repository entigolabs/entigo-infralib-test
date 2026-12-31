package oracle

import (
	"context"
	"fmt"
	"time"

	"github.com/oracle/oci-go-sdk/v65/dns"

	"github.com/entigolabs/entigo-infralib-test/logger"
	"github.com/entigolabs/entigo-infralib-test/retry"
)

// The zone is addressed by its OCID, which names a private zone without the
// scope and view that its name would need.

func newDNSClient(region string) (dns.DnsClient, error) {
	client, err := dns.NewDnsClientWithConfigurationProvider(ConfigProvider())
	if err != nil {
		return dns.DnsClient{}, err
	}
	client.SetRegion(region)
	return client, nil
}

// DNSRecordExistsE reports whether a zone holds a record of the type for the
// domain, a fully qualified name.
func DNSRecordExistsE(region, zoneID, domain, recordType string) (bool, error) {
	client, err := newDNSClient(region)
	if err != nil {
		return false, err
	}
	response, err := client.GetDomainRecords(context.Background(), dns.GetDomainRecordsRequest{
		ZoneNameOrId: &zoneID,
		Domain:       &domain,
		Rtype:        &recordType,
	})
	if err != nil {
		return false, err
	}
	return len(response.Items) > 0, nil
}

// WaitUntilDNSRecordExists polls until the zone holds the record.
func WaitUntilDNSRecordExists(t logger.T, region, zoneID, domain, recordType string, retries int, sleepBetweenRetries time.Duration) error {
	t.Helper()
	_, err := retry.DoWithRetryE(t, fmt.Sprintf("Wait for DNS record %s %s in zone %s", recordType, domain, zoneID), retries, sleepBetweenRetries, func() (string, error) {
		exists, err := DNSRecordExistsE(region, zoneID, domain, recordType)
		if err != nil {
			return "", err
		}
		if !exists {
			return "", fmt.Errorf("DNS record %s %s not found yet", recordType, domain)
		}
		return "DNS record found", nil
	})
	return err
}

// DeleteDNSRecordsE deletes every record of the domain in the zone, of any
// type. A test that made external-dns write a record removes it with this,
// since external-dns under policy upsert-only never deletes one.
func DeleteDNSRecordsE(region, zoneID, domain string) error {
	client, err := newDNSClient(region)
	if err != nil {
		return err
	}
	_, err = client.DeleteDomainRecords(context.Background(), dns.DeleteDomainRecordsRequest{
		ZoneNameOrId: &zoneID,
		Domain:       &domain,
	})
	return err
}
